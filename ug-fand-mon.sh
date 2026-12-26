#!/bin/sh
# ug-fand-mon.sh — READ-ONLY fan + temperature monitor for the UGREEN iDX6011 non-Pro.
#
# Purpose: log CPU / iGPU / NVMe / disk temps AND system-fan RPM over time to see
# what the STOCK firmware fan curve actually does during heavy work
# Useful to design your own ug-fand curve.
#
# SAFETY — this tool never writes a fan register:
#   * It uses ONLY the EC READ command (0x80) to read the tachometer bytes. There is
#     deliberately NO ec_write / no 0x81 / no fan-duty write anywhere in this file.
#     (Writing 0x80+address to the EC command/data ports is the standard EC-RAM READ
#      handshake —the same one the upstream non-Pro EC probe uses;
#      it does not modify any EC RAM and does not touch fan state.)
#   * Temps come from sysfs hwmon (pure reads). NOTE: this model has NO separate
#     iGPU temp sensor (the Arc iGPU is on the CPU die) — `cpu_c` (coretemp
#     "Package id 0" / max core) IS the die temp and reflects iGPU load too
#     (e.g. hardware transcoding or ML heat shows up in cpu_c).
#   * SPIN-DOWN SAFE: disk temps are read with `smartctl -n standby` so a sleeping HDD
#     is SKIPPED (never woken). Disks only show a temp while already spun up by real work.
#
# Usage:  sudo sh ug-fand-mon.sh [interval_seconds]      (default 10s)
#         CSV -> /var/log/ug-fand-mon.csv   (also a live snapshot at /run/ug-fand-mon/status)
#         stop with Ctrl-C (or kill); read-only, so stopping changes nothing.
set -u

INTERVAL="${1:-10}"
case "$INTERVAL" in ""|*[!0-9]*) echo "interval must be a whole number of seconds"; exit 1 ;; esac
[ "$INTERVAL" -ge 1 ] || { echo "interval must be at least 1 second"; exit 1; }
CSV_MAX=$((20 * 1024 * 1024))   # /var/log is RAM on Unraid: rotate to .1 past 20 MB
CSV="${UGMON_CSV:-/var/log/ug-fand-mon.csv}"
STATUS_DIR=/run/ug-fand-mon
STATUS="$STATUS_DIR/status"
LOCK=/run/ug-ec.lock          # share ug-fand's EC lock (serialize EC reads if it ever runs too)

[ "$(id -u)" = "0" ] || { echo "run as root"; exit 1; }
[ -e /dev/port ]      || { echo "/dev/port missing — cannot read EC ports"; exit 1; }
case "$(cat /sys/class/dmi/id/product_name 2>/dev/null)" in
    *Pro*) echo "this is an iDX6011 Pro: its tachs are not at 0x96/0x98 — refusing"; exit 2 ;;
    *iDX6011*|*iDX6012*) : ;;
    *) echo "not a non-Pro iDX6011 (DMI product_name) — refusing"; exit 2 ;;
esac

pr()  { dd if=/dev/port bs=1 count=1 skip="$1" 2>/dev/null | od -An -tu1 | tr -d ' '; }
# Octal escape: correct in any POSIX sh (a \x escape is a bash extension; dash writes the literal text).
pw()  { printf "\\$(printf '%03o' "$2")" | dd of=/dev/port bs=1 count=1 seek="$1" conv=notrunc 2>/dev/null; }
EC_SC=$((0x66)); EC_DATA=$((0x62))
ecw()   { _m=$1; _w=$2; for _i in $(seq 1 300); do _s=$(pr $EC_SC); [ $((( _s & _m ) != 0)) -eq "$_w" ] && return 0; done; return 1; }
# READ-ONLY EC access (command 0x80). NO write command (0x81) exists in this script.
ec_rd() { ecw 2 0 || { echo ""; return; }; pw $EC_SC 0x80; ecw 2 0 || { echo ""; return; }; pw $EC_DATA "$1"; ecw 1 1 || { echo ""; return; }; pr $EC_DATA; }

fan_rpm() {  # $1 = hi-byte EC reg (non-Pro: 0x96 sysfan1, 0x98 sysfan2); RPM = hi*256+lo
    _hi=$(ec_rd "$1"); _lo=$(ec_rd $(( $1 + 1 )))
    [ -n "$_hi" ] && [ -n "$_lo" ] && echo $(( _hi * 256 + _lo )) || echo ""
}

hwmon_max() {  # $1 = hwmon "name" substring; echoes the max temp in whole deg C (or "")
    _want="$1"; _best=""
    for _h in /sys/class/hwmon/hwmon*; do
        [ -r "$_h/name" ] || continue
        case "$(cat "$_h/name" 2>/dev/null)" in *"$_want"*) ;; *) continue ;; esac
        for _t in "$_h"/temp*_input; do
            [ -r "$_t" ] || continue
            _v=$(cat "$_t" 2>/dev/null); [ -n "$_v" ] || continue
            _c=$(( _v / 1000 )); [ "$_c" -gt 0 ] || continue
            if [ -z "$_best" ] || [ "$_c" -gt "$_best" ]; then _best="$_c"; fi
        done
    done
    echo "$_best"
}

disk_line() {  # per-disk: "sdb:46" if spun up, "sdb:(standby)" if asleep (NOT woken)
    _out=""; _max=""
    for _d in /dev/sd?; do
        [ -e "$_d" ] || continue
        _n=$(basename "$_d")
        # -n standby: smartctl returns WITHOUT spinning up a standby disk
        _t=$(smartctl -n standby -A "$_d" 2>/dev/null | awk '/Temperature_Cel|Airflow_Temperature/{print $10; exit}')
        if [ -n "$_t" ]; then
            _out="$_out${_out:+ }$_n:$_t"
            if [ -z "$_max" ] || [ "$_t" -gt "$_max" ] 2>/dev/null; then _max="$_t"; fi
        else
            _out="$_out${_out:+ }$_n:(standby)"
        fi
    done
    # emit "max|detail" so the caller gets the max back out of this subshell ($()).
    echo "$_max|$_out"
}

mkdir -p "$STATUS_DIR"
[ -f "$CSV" ] || echo "ts,cpu_c,nvme_c,sysfan1_rpm,sysfan2_rpm,maxdisk_c,disk_detail" > "$CSV"

running=1
trap 'running=0' INT TERM
echo "ug-fand-mon (READ-ONLY): logging every ${INTERVAL}s to $CSV  (Ctrl-C to stop)"

while [ "$running" = "1" ]; do
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    cpu=$(hwmon_max coretemp); [ -n "$cpu" ] || cpu=$(hwmon_max acpitz)   # = CPU+iGPU die temp
    nvme=$(hwmon_max nvme)
    # EC fan reads under the shared lock (hygiene; harmless if flock unavailable)
    if command -v flock >/dev/null 2>&1; then
        f=$( ( flock 9; echo "$(fan_rpm 0x96)|$(fan_rpm 0x98)" ) 9>"$LOCK" )
    else
        f="$(fan_rpm 0x96)|$(fan_rpm 0x98)"
    fi
    sf1=${f%%|*}; sf2=${f##*|}
    disks=$(disk_line); DISK_MAX=${disks%%|*}; disks=${disks#*|}
    if [ "$(stat -c %s "$CSV" 2>/dev/null || echo 0)" -gt "$CSV_MAX" ]; then
        mv -f "$CSV" "$CSV.1"; echo "ts,cpu_c,nvme_c,sysfan1_rpm,sysfan2_rpm,maxdisk_c,disk_detail" > "$CSV"
    fi
    printf '%s,%s,%s,%s,%s,%s,%s\n' "$ts" "$cpu" "$nvme" "$sf1" "$sf2" "$DISK_MAX" "$disks" >> "$CSV"
    # live snapshot for dashboards / a quick look
    {
        echo "ts=$ts"; echo "cpu_c=$cpu"; echo "nvme_c=$nvme"
        echo "sysfan1_rpm=$sf1"; echo "sysfan2_rpm=$sf2"; echo "maxdisk_c=$DISK_MAX"; echo "disks=$disks"
    } > "$STATUS.tmp" && mv "$STATUS.tmp" "$STATUS"
    # interruptible sleep
    _s=0; while [ "$_s" -lt "$INTERVAL" ] && [ "$running" = "1" ]; do sleep 1; _s=$((_s+1)); done
done
echo "ug-fand-mon stopped (read-only; nothing changed)."

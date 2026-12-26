#!/bin/bash
# Runs every failure scenario in a throwaway Linux namespace: fake root, tmpfs over
# /run, /boot, /var/log, /usr/local and /sys/class, a private copy of /etc, and a stub ug-fand.
# The real files stay read-only to the tests: run them as a NORMAL user (they refuse
# real root, so run them on a desktop Linux box, not on the NAS itself).
# Needs: util-linux unshare with unprivileged user namespaces, bash, dash or sh.
set -u
[ "$(id -u)" != 0 ] || { echo "run the tests as a normal user, not root"; exit 1; }
D="$(cd "$(dirname "$0")" && pwd)"
fails=0
for t in release_dmi sup_exit2 sup_crashloop sup_crashloop_fail wd_relaunch wd_hang \
         wd_hang_recover wd_hang_cycle start_stray start_pro uninst_ok uninst_reversed \
         uninst_releasefail uninst_slowexit uninst_lockbusy; do
    r=0; [ "$t" = release_dmi ] && r=1
    out=$(REAL_RELEASE=$r unshare -rmpf --mount-proc bash "$D/scenario.sh" "$t" 2>&1 | grep -E '^(PASS|FAIL)')
    echo "$out"
    grep -q '^FAIL' <<<"$out" && fails=$((fails + 1))
    [ -n "$out" ] || { echo "FAIL $t (no result)"; fails=$((fails + 1)); }
done
echo "---"; [ "$fails" = 0 ] && echo "all scenarios passed" || { echo "$fails scenario(s) failed"; exit 1; }

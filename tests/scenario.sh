#!/bin/bash
# One scenario per call, inside unshare -rmpf (fake root, private mounts and pids).
# Do not run it directly: use tests/run.sh, which never touches the real system.
set -u
# Guard: this mounts tmpfs over /run, /boot and more. Only ever inside a user
# namespace (uid_map is "0 0 4294967295" on the real system, even for root).
read -r _in _out _len < /proc/self/uid_map
[ "$_len" != 4294967295 ] || { echo "refusing: not in a throwaway namespace (use tests/run.sh)"; exit 1; }
# Real root inside the namespace could still write the real files if a mount
# failed. Run the tests as a normal user (then real files are read-only anyway).
[ "$_out" != 0 ] || { echo "refusing: run the tests as a normal user, not root"; exit 1; }
# tests/run.sh starts this as PID 1 of a fresh PID namespace.
[ "$$" = 1 ] || { echo "refusing: use tests/run.sh"; exit 1; }
T=$(cd "$(dirname "$0")/.." && pwd)
for d in /run /boot /var/log /usr/local /sys/class; do
    mount -t tmpfs t "$d" && [ "$(stat -f -c %T "$d")" = tmpfs ] || { echo "FAIL could not mount tmpfs on $d"; exit 1; }
done
mkdir -p /usr/local/bin /usr/local/sbin
# start.sh writes /etc/ug-fand/config: give it a private copy of /etc.
_etc=$(mktemp -d -p /run); cp -r /etc/. "$_etc" 2>/dev/null
mount --bind "$_etc" /etc && mkdir -p /etc/ug-fand || { echo "FAIL could not bind a private /etc"; exit 1; }
mkdir -p /sys/class/dmi/id; echo "${BOARD:-iDX6011}" > /sys/class/dmi/id/product_name
P=/boot/config/ug-fand; mkdir -p $P
cp $T/*.sh $P/; cp $T/config.example $P/config
cat > $P/ug-fand <<'S'
#!/bin/sh
mode=$(cat /run/stub-mode 2>/dev/null || echo run)
echo "start $mode" >> /run/stub.log
case $mode in
 exit2) exit 2;;
 crash) exit 1;;
 frozen) trap 'exit 0' TERM; mkdir -p /run/ug-fand; touch /run/ug-fand/status; while :; do sleep 1; done;;
 stale) trap 'exit 0' TERM; mkdir -p /run/ug-fand; touch -d '-10 min' /run/ug-fand/status; while :; do sleep 1; done;;
 hang) trap '' TERM; mkdir -p /run/ug-fand; touch -d '-10 min' /run/ug-fand/status; while :; do sleep 1; done;;
 *) trap 'echo exit >> /run/stub.log; exit 0' TERM; mkdir -p /run/ug-fand; while :; do touch /run/ug-fand/status; sleep 1; done;;
esac
S
if [ "${REAL_RELEASE:-0}" != 1 ]; then
cat > $P/ug-fand-release.sh <<'S'
echo call >> /run/release-calls; exit $(cat /run/stub-release-rc 2>/dev/null || echo 0)
S
fi
pass(){ echo "PASS $*"; }; fail(){ echo "FAIL $*"; }
calls(){ wc -l < /run/release-calls 2>/dev/null || echo 0; }
WD="bash $P/ug-fand-watchdog.sh"
case "$1" in
release_dmi)
  for b in "iDX6011 Pro" "iDX6012" "SomeBoard" ; do echo "$b" > /sys/class/dmi/id/product_name
    sh $P/ug-fand-release.sh >/dev/null; rc=$?; [ $rc = 4 ] && pass "release refuses '$b' (rc 4)" || fail "release '$b' rc=$rc"; done
  echo iDX6011 > /sys/class/dmi/id/product_name; sh $P/ug-fand-release.sh >/dev/null; rc=$?
  { [ $rc = 1 ] || [ $rc = 2 ]; } && pass "release on non-Pro passes the DMI guard (rc $rc: no usable /dev/port here)" || fail "non-Pro rc=$rc";;
sup_exit2)
  echo exit2 > /run/stub-mode; sh $P/start.sh >/dev/null; sleep 3
  [ -f /run/ug-fand.stopped ] && [ "$(calls)" = 0 ] && pass "exit 2 -> tombstone, no release" || fail "exit2 tomb=$(ls /run/ug-fand.stopped 2>&1) calls=$(calls)";;
sup_crashloop)
  echo crash > /run/stub-mode; sh $P/start.sh >/dev/null; sleep 13
  [ -f /run/ug-fand.stopped ] && [ "$(calls)" = 1 ] && [ ! -f /run/ug-fand.release-pending ] && pass "crashloop -> 1 release + tombstone" || fail "crashloop calls=$(calls) starts=$(grep -c start /run/stub.log)";;
sup_crashloop_fail)
  echo crash > /run/stub-mode; echo 2 > /run/stub-release-rc; sh $P/start.sh >/dev/null; sleep 20
  [ -f /run/ug-fand.release-pending ] && [ "$(calls)" = 5 ] && pass "release failing -> 5 tries + pending" || fail "calls=$(calls) pending=$(ls /run/ug-fand.release-pending 2>&1)"
  echo 0 > /run/stub-release-rc; $WD; [ ! -f /run/ug-fand.release-pending ] && pass "watchdog retries pending release and clears it" || fail "pending not cleared"
  $WD; grep -q 'ug-fand stopped' /var/log/ug-fand.log && pass "tombstone -> 'stopped' notice" || fail "no stopped notice";;
wd_relaunch)
  sh $P/start.sh >/dev/null; sleep 2; pkill -f '[u]g-fand-supervisor'; pkill -x ug-fand; sleep 2
  $WD; sleep 3
  [ "$(calls)" = 1 ] && pgrep -x ug-fand >/dev/null && pgrep -f '[u]g-fand-supervisor' >/dev/null && pass "dead supervisor -> release + relaunch" || fail "calls=$(calls) daemon=$(pgrep -x ug-fand)";;
wd_hang)
  sh $P/start.sh >/dev/null; sleep 2; echo hang > /run/stub-mode; pkill -x ug-fand; sleep 4
  $WD; sleep 3; n1=$(cat /run/ug-fand.stale-count)
  $WD; sleep 4; n2=$(cat /run/ug-fand.stale-count)
  $WD; sleep 2
  [ "$n1" = 1 ] && [ "$n2" = 2 ] && [ -f /run/ug-fand.stopped ] && [ "$(calls)" = 1 ] && ! pgrep -x ug-fand >/dev/null && ! pgrep -f '[u]g-fand-supervisor' >/dev/null \
    && pass "hang -> TERM, KILL, then stop + release" || fail "hang n1=$n1 n2=$n2 calls=$(calls) daemon=$(pgrep -x ug-fand) tomb=$(ls /run/ug-fand.stopped 2>&1)"
  echo run > /run/stub-mode; sh $P/start.sh >/dev/null; sleep 3; $WD
  pgrep -x ug-fand >/dev/null && [ ! -f /run/ug-fand.stale-count ] && pass "start.sh after a hang-stop runs again" || fail "restart after hang";;
wd_hang_recover)
  sh $P/start.sh >/dev/null; sleep 2; echo stale > /run/stub-mode; pkill -x ug-fand; sleep 4
  $WD; sleep 1; echo run > /run/stub-mode; sleep 4; $WD
  [ ! -f /run/ug-fand.stale-count ] && grep -q 'ug-fand back' /var/log/ug-fand.log && [ "$(calls)" = 0 ] && pass "hang fixed by one restart -> 'back', no release" || fail "recover count=$(cat /run/ug-fand.stale-count 2>&1)";;
start_stray)
  chmod +x $P/ug-fand; setsid $P/ug-fand >/dev/null 2>&1 & sleep 1; sh $P/start.sh >/dev/null; sleep 4
  [ "$(pgrep -cx ug-fand)" = 1 ] && grep -q 'without the supervisor' /var/log/ug-fand.log && pass "stray daemon stopped, one daemon left" || fail "daemons=$(pgrep -cx ug-fand)";;
uninst_ok)
  printf 'line1\n# >>> ug-fand >>>\nsh x\n# <<< ug-fand <<<\nemhttp &\n' > /boot/config/go
  sh $P/start.sh >/dev/null; sleep 2; sh $P/uninstall.sh >/dev/null
  [ "$(cat /boot/config/go)" = "$(printf 'line1\nemhttp &')" ] && [ ! -d $P ] && ls /boot/config/go.bak-ugfand-* >/dev/null && ! pgrep -x ug-fand >/dev/null && pass "uninstall removes block, files, keeps backup" || fail "go=$(cat /boot/config/go | tr '\n' '|')";;
uninst_reversed)
  printf 'a\n# <<< ug-fand <<<\nb\n# >>> ug-fand >>>\nemhttp &\n' > /boot/config/go; cp /boot/config/go /run/go.orig
  sh $P/start.sh >/dev/null; sleep 2; sh $P/uninstall.sh >/dev/null
  cmp -s /boot/config/go /run/go.orig && pass "reversed markers -> go untouched" || fail "go changed";;
uninst_releasefail)
  printf 'a\n# >>> ug-fand >>>\nx\n# <<< ug-fand <<<\n' > /boot/config/go; cp /boot/config/go /run/go.orig
  sh $P/start.sh >/dev/null; sleep 2; echo 2 > /usr/local/sbin/stub; echo 2 > /run/stub-release-rc
  sh $P/uninstall.sh >/dev/null; rc=$?
  [ $rc = 1 ] && [ -d $P ] && cmp -s /boot/config/go /run/go.orig && [ -f /run/ug-fand.release-pending ] && pass "release fails -> abort, nothing removed" || fail "rc=$rc dir=$(ls -d $P 2>&1)";;
uninst_slowexit)
  cat > $P/ug-fand <<'S'
#!/bin/sh
trap 'sleep 4; echo late-exit >> /run/order; exit 0' TERM
while :; do sleep 1; done
S
  cat > $P/ug-fand-release.sh <<'S'
echo release >> /run/order; echo call >> /run/release-calls; exit 0
S
  sh $P/start.sh >/dev/null; sleep 2; sh $P/uninstall.sh >/dev/null
  [ "$(tr '\n' ' ' < /run/order)" = "late-exit release " ] && pass "slow daemon exit lands before the release" || fail "order=$(tr '\n' ' ' < /run/order)";;
start_pro)
  echo "iDX6011 Pro" > /sys/class/dmi/id/product_name
  sh $P/start.sh >/dev/null; rc=$?; sleep 2
  [ $rc = 1 ] && ! pgrep -x ug-fand >/dev/null && pass "start.sh refuses a Pro, no daemon" || fail "pro rc=$rc daemon=$(pgrep -x ug-fand)";;
wd_hang_cycle)
  echo frozen > /run/stub-mode; sh $P/start.sh >/dev/null
  for i in 1 2 3; do
    sleep 3; $WD; touch -d '-10 min' /run/ug-fand/status; $WD
  done
  sleep 2
  [ -f /run/ug-fand.stopped ] && [ "$(calls)" = 1 ] && ! pgrep -x ug-fand >/dev/null && pass "daemon hanging after each restart -> stop + release on the 3rd" || fail "cycle calls=$(calls) tomb=$(ls /run/ug-fand.stopped 2>&1) hangs=$(wc -l < /run/ug-fand.hangs)";;
uninst_lockbusy)
  printf 'a\n# >>> ug-fand >>>\nx\n# <<< ug-fand <<<\n' > /boot/config/go
  setsid flock /run/ug-fand.launcher.lock sleep 30 >/dev/null 2>&1 & sleep 1
  sh $P/uninstall.sh >/dev/null; rc=$?
  [ $rc = 1 ] && [ -d $P ] && [ -f /run/ug-fand.release-pending ] && pass "launcher lock busy -> abort, release left to the watchdog" || fail "lockbusy rc=$rc pending=$(ls /run/ug-fand.release-pending 2>&1)";;
esac

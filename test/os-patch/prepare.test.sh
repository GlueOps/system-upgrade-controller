#!/bin/sh
# prepare.sh with kubectl and the clock replaced by stubs. Runs in the Plan's
# prepare image (busybox sh, real jq).
. /repo/test/os-patch/lib.sh
DIR=/repo/charts/glueops-system-upgrade-controller/files/os-patch
MARK=/var/lib/system-upgrade/done-os-patch-hash1
MEMBERS3='{"members":[{"ID":1,"name":"a"},{"ID":2,"name":"b"},{"ID":3,"name":"c"}]}'

setup() {
  reset
  mkdir -p /var/run/secrets/kubernetes.io/serviceaccount "$T/fx"
  echo ns > /var/run/secrets/kubernetes.io/serviceaccount/namespace
  printf 'cp-a=True\ncp-b=True\ncp-c=True\n' > "$T/fx/nodes"
  echo "$MEMBERS3" > "$T/fx/members"
  echo 2000000 > "$T/fx/deadline"
  echo ok > "$T/fx/drain"
  echo '{"spec":{}}' > "$T/fx/plan"
  : > "$T/fx/unschedulable"
  : > "$T/fx/sleeps"
  # the script's own clock: `date +%s` and sleep. Every other date call is the real one.
  stub date 'if [ "$*" = "+%s" ]; then cat /t/clock; else exec /bin/date "$@"; fi'
  # sleep moves the clock. A test can also have the nth sleep run a hook (/t/fx/on-sleep-<n>), and
  # stop a script that would wait for ever (/t/fx/stop-after-sleeps).
  stub sleep '
case "$1" in *[!0-9]*) ;; *) echo $(( $(cat /t/clock) + $1 )) > /t/clock ;; esac
echo x >> /t/fx/sleeps; n=$(wc -l < /t/fx/sleeps)
[ -e "/t/fx/on-sleep-$n" ] && sh "/t/fx/on-sleep-$n"
if [ -e /t/fx/stop-after-sleeps ] && [ "$n" -ge "$(cat /t/fx/stop-after-sleeps)" ]; then kill "$PPID"; fi
exit 0'
  stub kubectl '
case "$*" in
  "get nodes"*) [ -e /t/fx/nodes-error ] && exit 1; cat /t/fx/nodes ;;
  *"get pods -l component=etcd"*) echo pod/etcd-a ;;
  *"get plan"*) cat /t/fx/plan ;;
  "get node node-a"*) cat /t/fx/unschedulable ;;
  *"endpoint health"*) [ ! -e /t/fx/etcd-unhealthy ] ;;
  *"member list"*) cat /t/fx/members ;;
  *"get pod "*) printf apply-job ;;
  *"get job "*) [ -e /t/fx/job-error ] && { rm /t/fx/job-error; exit 1; }; printf "{\"spec\":{\"activeDeadlineSeconds\":%s},\"status\":{\"startTime\":\"%s\"}}" "$(cat /t/fx/deadline)" "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" ;;
  drain*)
    case "$(cat /t/fx/drain)" in
      ok) exit 0 ;;
      error-once) echo ok > /t/fx/drain; exit 1 ;;
      held) case "$*" in *--disable-eviction*) exit 0 ;; esac
            t=$(printf "%s" "$*" | sed -n "s/.*--timeout=\([0-9]*\)s.*/\1/p"); echo $(( $(cat /t/clock) + ${t:-0} )) > /t/clock; exit 1 ;;
      stuck) t=$(printf "%s" "$*" | sed -n "s/.*--timeout=\([0-9]*\)s.*/\1/p"); echo $(( $(cat /t/clock) + ${t:-0} )) > /t/clock; exit 1 ;;
    esac ;;
esac'
}

run() {
  env PATH="$T/bin:$PATH" SYSTEM_UPGRADE_NODE_NAME=node-a SYSTEM_UPGRADE_POD_NAME=pod-a \
    SYSTEM_UPGRADE_PLAN_NAME=os-patch SYSTEM_UPGRADE_PLAN_LATEST_HASH=hash1 ETCD_WAIT_MINUTES=2 "$@" \
    sh "$DIR/prepare.sh" > "$T/out" 2>&1
}
drains() { grep -c '^kubectl drain' "$T/calls"; }
health_checks() { grep -c 'endpoint health' "$T/calls"; }

echo "a healthy cluster: one drain, with budgets, for the whole cap, and etcd checked before and after"
setup; run DRAIN_CAP_HOURS=24; expect_rc $? 0 "exits 0"
[ "$(drains)" = 1 ] && ok "one drain" || bad "one drain (got $(drains))"
expect_called '^kubectl drain node-a --pod-selector=!upgrade.cattle.io/controller --ignore-daemonsets --delete-emptydir-data --force --timeout=86400s$' "the right flags, the controller's own pods left alone"
expect_not_called 'disable-eviction' "budgets were never bypassed"
[ "$(health_checks)" = 2 ] && ok "etcd checked before and after the drain" || bad "etcd checked before and after the drain (got $(health_checks))"

echo "the gate fails closed when the nodes cannot be listed"
setup; touch "$T/fx/nodes-error"; run; expect_fail $? "fails"
expect_not_called '^kubectl drain' "no drain"

echo "a control-plane node that is not Ready stops it"
setup; printf 'cp-a=True\ncp-b=False\ncp-c=True\n' > "$T/fx/nodes"; run; expect_fail $? "fails"
expect_not_called '^kubectl drain' "no drain"

echo "two etcd members for three control-plane nodes stop it"
setup; echo '{"members":[{"ID":1},{"ID":2}]}' > "$T/fx/members"; run; expect_fail $? "fails"
expect_not_called '^kubectl drain' "no drain"

echo "an empty answer from etcd stops it"
setup; : > "$T/fx/members"; run; expect_fail $? "fails"
expect_not_called '^kubectl drain' "no drain"

echo "a learner is not counted as a voting member"
setup; echo '{"members":[{"ID":1},{"ID":2},{"ID":3},{"ID":4,"isLearner":true}]}' > "$T/fx/members"; run; expect_rc $? 0 "exits 0"
setup; echo '{"members":[{"ID":1},{"ID":2},{"ID":3,"isLearner":true}]}' > "$T/fx/members"; run; expect_fail $? "a learner in place of a member fails"

echo "unhealthy etcd stops it"
setup; touch "$T/fx/etcd-unhealthy"; run; expect_fail $? "fails"
expect_not_called '^kubectl drain' "no drain"

echo "no etcd pods to ask stops it"
setup; sed -i 's|echo pod/etcd-a|true|' "$T/bin/kubectl"; run; expect_fail $? "fails"

echo "etcd going bad during the drain stops the node before it is patched"
setup; sed -i 's|^      ok) exit 0 ;;|      ok) touch /t/fx/etcd-unhealthy; exit 0 ;;|' "$T/bin/kubectl"; run; rc=$?
expect_fail "$rc" "fails after the drain"
[ "$(drains)" = 1 ] && ok "the drain had run" || bad "the drain had run (got $(drains))"

echo "too little time left before the Job deadline stops it, for the cap it was given"
setup; echo 90000 > "$T/fx/deadline"; run DRAIN_CAP_HOURS=24; expect_fail $? "25h left is not enough for a 24h cap"
expect_not_called '^kubectl drain' "no drain"
setup; echo 90000 > "$T/fx/deadline"; run DRAIN_CAP_HOURS=1; expect_rc $? 0 "25h left is enough for a 1h cap"

echo "the run after the reboot does nothing"
setup; echo boot-0 > "$MARK"; touch "$T/fx/etcd-unhealthy"; run; expect_rc $? 0 "exits 0"
expect_not_called '^kubectl' "nothing was asked of the cluster"

echo "settings that are not whole numbers are refused before anything else"
for bad_value in "DRAIN_CAP_HOURS=2d" "DRAIN_CAP_HOURS=08" "DRAIN_CAP_HOURS=1.5" "DRAIN_LAST_CALL_MINUTES=10m" "DRAIN_LAST_CALL_MINUTES=0"; do
  setup; run "$bad_value"; expect_fail $? "refuses $bad_value"
  expect_not_called '^kubectl' "nothing was asked of the cluster"
done

echo "an API error before the cap does not end the first stage"
setup; echo error-once > "$T/fx/drain"; run DRAIN_CAP_HOURS=24; expect_rc $? 0 "exits 0"
[ "$(drains)" = 2 ] && ok "the drain was started again" || bad "the drain was started again (got $(drains))"
expect_not_called 'disable-eviction' "budgets were never bypassed"

echo "at the cap, a last call without budgets"
setup; echo held > "$T/fx/drain"; run DRAIN_CAP_HOURS=24 DRAIN_LAST_CALL_MINUTES=10; expect_rc $? 0 "exits 0"
expect_called '^kubectl drain .* --disable-eviction --timeout=10m$' "the last call ignores budgets"
[ "$(( $(cat "$T/clock") - 1000000 ))" -ge 86400 ] && ok "not before the cap" || bad "not before the cap"

echo "a node that never empties still lets the patch go ahead, after etcd is checked again"
setup; echo stuck > "$T/fx/drain"; run DRAIN_CAP_HOURS=1; expect_rc $? 0 "exits 0"
expect_called 'disable-eviction' "the last call ran"
[ "$(health_checks)" = 2 ] && ok "etcd checked again" || bad "etcd checked again (got $(health_checks))"

echo "the health check asks about the whole etcd cluster"
setup; run; expect_called 'endpoint health --cluster' "--cluster"

echo "etcd that recovers is waited for"
setup; touch "$T/fx/etcd-unhealthy"; echo 'rm /t/fx/etcd-unhealthy' > "$T/fx/on-sleep-2"; run; expect_rc $? 0 "exits 0"
[ "$(drains)" = 1 ] && ok "drains once etcd is back" || bad "drains once etcd is back (got $(drains))"

echo "a Job deadline that cannot be read is asked for again, not ignored"
setup; touch "$T/fx/job-error"; echo 3600 > "$T/fx/deadline"; run DRAIN_CAP_HOURS=24; expect_fail $? "fails on the deadline once it is read"
expect_not_called '^kubectl drain' "no drain"

echo "the time a node needs counts the last call and the second etcd wait"
# cap 1h + last call 10m + drain step 10m + etcd 2m + 2h = 202m
setup; echo $((201 * 60)) > "$T/fx/deadline"; run DRAIN_CAP_HOURS=1 DRAIN_LAST_CALL_MINUTES=10; expect_fail $? "201m is not enough"
setup; echo $((204 * 60)) > "$T/fx/deadline"; run DRAIN_CAP_HOURS=1 DRAIN_LAST_CALL_MINUTES=10; expect_rc $? 0 "204m is enough"

echo "the defaults: a 24h cap and a 10m last call"
setup; echo held > "$T/fx/drain"; run; expect_rc $? 0 "exits 0"
expect_called '^kubectl drain .* --timeout=86400s$' "24h"
expect_called '^kubectl drain .* --disable-eviction --timeout=10m$' "10m"

# The window. `date` is the real one for everything but +%s, so these are built around now, in UTC.
today=$(/bin/date -u +%A | tr 'A-Z' 'a-z')
tomorrow=$(/bin/date -u -d @$(( $(/bin/date -u +%s) + 86400 )) +%A | tr 'A-Z' 'a-z')
open_window="{\"spec\":{\"window\":{\"days\":[\"$today\",\"$tomorrow\"],\"startTime\":\"00:00\",\"endTime\":\"23:59:59\",\"timeZone\":\"UTC\"}}}"
closed_window="{\"spec\":{\"window\":{\"days\":[\"$(/bin/date -u -d @$(( $(/bin/date -u +%s) + 3 * 86400 )) +%A | tr 'A-Z' 'a-z')\"],\"startTime\":\"00:00\",\"endTime\":\"23:59\",\"timeZone\":\"UTC\"}}}"

echo "inside the window the node is drained"
setup; echo "$open_window" > "$T/fx/plan"; run; expect_rc $? 0 "exits 0"
[ "$(drains)" = 1 ] && ok "one drain" || bad "one drain (got $(drains))"

echo "outside the window a node that has not started waits, and is not drained"
setup; echo "$closed_window" > "$T/fx/plan"; echo 5 > "$T/fx/stop-after-sleeps"; run
expect_not_called '^kubectl drain' "no drain"
expect_not_called 'endpoint health' "etcd is not even asked yet"

echo "it is drained when the window opens"
setup; echo "$closed_window" > "$T/fx/plan"; echo "echo '$open_window' > /t/fx/plan" > "$T/fx/on-sleep-3"; run; expect_rc $? 0 "exits 0"
[ "$(drains)" = 1 ] && ok "one drain" || bad "one drain (got $(drains))"

echo "a window that closes during the etcd wait is waited for again"
setup; echo "$open_window" > "$T/fx/plan"; touch "$T/fx/etcd-unhealthy"
echo "echo '$closed_window' > /t/fx/plan; rm /t/fx/etcd-unhealthy" > "$T/fx/on-sleep-1"; echo 6 > "$T/fx/stop-after-sleeps"; run
expect_not_called '^kubectl drain' "no drain"

echo "a window the script cannot read fails, it does not guess"
setup; echo '{"spec":{"window":{"days":["monday"],"startTime":"3pm","endTime":"5pm"}}}' > "$T/fx/plan"; run; expect_fail $? "fails"
expect_not_called '^kubectl drain' "no drain"

echo "a node whose drain began in an earlier attempt does not wait for the window, and keeps its cap"
setup; echo "$closed_window" > "$T/fx/plan"; echo true > "$T/fx/unschedulable"
echo $(( 1000000 - 80000 )) > /var/lib/system-upgrade/draining-since-os-patch-hash1; run DRAIN_CAP_HOURS=24; expect_rc $? 0 "exits 0"
expect_called '^kubectl drain .* --timeout=6400s$' "the drain has what was left of the cap"

echo "but one that was uncordoned since starts from the beginning"
setup; echo "$closed_window" > "$T/fx/plan"; echo 5 > "$T/fx/stop-after-sleeps"
echo $(( 1000000 - 80000 )) > /var/lib/system-upgrade/draining-since-os-patch-hash1; run
expect_not_called '^kubectl drain' "waits for the window: no drain"

echo "the start of a drain is recorded for the attempts that follow"
setup; run; [ "$(cat /var/lib/system-upgrade/draining-since-os-patch-hash1 2>/dev/null)" = 1000000 ] && ok "recorded" || bad "recorded"

finish

#!/bin/sh
# prepare.sh and check-etcd.sh with kubectl and the clock replaced by stubs. Runs in the Plan's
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
  # the script's own clock: `date +%s` and sleep. Every other date call is the real one.
  stub date 'if [ "$*" = "+%s" ]; then cat /t/clock; else exec /bin/date "$@"; fi'
  stub sleep 'case "$1" in *[!0-9]*) ;; *) echo $(( $(cat /t/clock) + $1 )) > /t/clock ;; esac'
  stub kubectl '
case "$*" in
  "get nodes"*) [ -e /t/fx/nodes-error ] && exit 1; cat /t/fx/nodes ;;
  *"get pods -l component=etcd"*) echo pod/etcd-a ;;
  *"endpoint health"*) [ ! -e /t/fx/etcd-unhealthy ] ;;
  *"member list"*) cat /t/fx/members ;;
  *"get plan"*) echo "{\"spec\":{}}" ;;
  *"get pod "*) printf apply-job ;;
  *"get job "*) printf "{\"spec\":{\"activeDeadlineSeconds\":%s},\"status\":{\"startTime\":\"%s\"}}" "$(cat /t/fx/deadline)" "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" ;;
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
  script=$1; shift
  env PATH="$T/bin:$PATH" SYSTEM_UPGRADE_NODE_NAME=node-a SYSTEM_UPGRADE_POD_NAME=pod-a \
    SYSTEM_UPGRADE_PLAN_NAME=os-patch SYSTEM_UPGRADE_PLAN_LATEST_HASH=hash1 ETCD_WAIT_MINUTES=2 "$@" \
    sh "$DIR/$script" > "$T/out" 2>&1
}
drains() { grep -c '^kubectl drain' "$T/calls"; }

echo "the gate passes on a healthy cluster"
setup; run check-etcd.sh; expect_rc $? 0 "exits 0"

echo "the gate fails closed when the nodes cannot be listed"
setup; touch "$T/fx/nodes-error"; run check-etcd.sh; expect_fail $? "fails"

echo "a control-plane node that is not Ready stops it"
setup; printf 'cp-a=True\ncp-b=False\ncp-c=True\n' > "$T/fx/nodes"; run check-etcd.sh; expect_fail $? "fails"

echo "two etcd members for three control-plane nodes stop it"
setup; echo '{"members":[{"ID":1},{"ID":2}]}' > "$T/fx/members"; run check-etcd.sh; expect_fail $? "fails"

echo "a learner is not counted as a voting member"
setup; echo '{"members":[{"ID":1},{"ID":2},{"ID":3},{"ID":4,"isLearner":true}]}' > "$T/fx/members"; run check-etcd.sh; expect_rc $? 0 "exits 0"
setup; echo '{"members":[{"ID":1},{"ID":2},{"ID":3,"isLearner":true}]}' > "$T/fx/members"; run check-etcd.sh; expect_fail $? "a learner in place of a member fails"

echo "unhealthy etcd stops it"
setup; touch "$T/fx/etcd-unhealthy"; run check-etcd.sh; expect_fail $? "fails"

echo "too little time left before the Job deadline stops it"
setup; echo 3600 > "$T/fx/deadline"; run check-etcd.sh DISRUPTION_BUDGET_MINUTES=1580; expect_fail $? "fails"

echo "the run after the reboot waits for nothing"
setup; echo boot-0 > "$MARK"; touch "$T/fx/etcd-unhealthy"; run prepare.sh; expect_rc $? 0 "exits 0"
expect_not_called '^kubectl drain' "no drain"
expect_not_called 'endpoint health' "no etcd check"

echo "a failed gate means no drain"
setup; touch "$T/fx/etcd-unhealthy"; run prepare.sh; expect_fail $? "fails"
expect_not_called '^kubectl drain' "no drain"

echo "a cap that is not a number is refused before anything else"
setup; run prepare.sh DRAIN_CAP_HOURS=2d; expect_fail $? "fails"
expect_not_called '^kubectl' "nothing was asked of the cluster"

echo "a clean drain is one drain, with budgets, for the whole cap"
setup; run prepare.sh DRAIN_CAP_HOURS=24; expect_rc $? 0 "exits 0"
[ "$(drains)" = 1 ] && ok "one drain" || bad "one drain (got $(drains))"
expect_called '^kubectl drain node-a --pod-selector=!upgrade.cattle.io/controller --ignore-daemonsets --delete-emptydir-data --force --timeout=86400s$' "the right flags, the controller's own pods left alone"
expect_not_called 'disable-eviction' "budgets were never bypassed"

echo "an API error before the cap does not end the first stage"
setup; echo error-once > "$T/fx/drain"; run prepare.sh DRAIN_CAP_HOURS=24; expect_rc $? 0 "exits 0"
[ "$(drains)" = 2 ] && ok "the drain was started again" || bad "the drain was started again (got $(drains))"
expect_not_called 'disable-eviction' "budgets were never bypassed"

echo "at the cap, a last call without budgets"
setup; echo held > "$T/fx/drain"; run prepare.sh DRAIN_CAP_HOURS=24 DRAIN_LAST_CALL=10m; expect_rc $? 0 "exits 0"
expect_called '^kubectl drain .* --disable-eviction --timeout=10m$' "the last call ignores budgets"
[ "$(( $(cat "$T/clock") - 1000000 ))" -ge 86400 ] && ok "not before the cap" || bad "not before the cap"

echo "a node that never empties still lets the patch go ahead"
setup; echo stuck > "$T/fx/drain"; run prepare.sh DRAIN_CAP_HOURS=1; expect_rc $? 0 "exits 0"
expect_called 'disable-eviction' "the last call ran"

finish

#!/bin/sh
# The Plan's prepare step, before the node is patched and rebooted (upgrade.sh):
#
#   1. The gate: etcd and every control plane healthy, and enough time left before the Job's
#      deadline. The controller has already kept the node from starting outside the Plan's window.
#   2. The drain, with a hard cap. For DRAIN_CAP_HOURS it is a normal drain: PodDisruptionBudgets
#      are honoured and each pod has its own terminationGracePeriodSeconds. Then a last call
#      without budgets. What is left after that is removed by the Plan's drain step, at once.
#   3. etcd and the control planes again: a long drain makes the first check old.
set -u
ETCDCTL="etcdctl --command-timeout=30s --dial-timeout=10s \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key"
DRAIN_CAP_HOURS="${DRAIN_CAP_HOURS:-24}"
DRAIN_LAST_CALL_MINUTES="${DRAIN_LAST_CALL_MINUTES:-10}"
ETCD_WAIT_MINUTES="${ETCD_WAIT_MINUTES:-120}"   # measured in time: with a member down one check can take minutes
whole_number() {
  case "$2" in
    ''|*[!0-9]*|0[0-9]*) echo "$1 must be a whole number without leading zeros, got '$2'"; exit 1 ;;
  esac
}
whole_number DRAIN_CAP_HOURS "$DRAIN_CAP_HOURS"
whole_number DRAIN_LAST_CALL_MINUTES "$DRAIN_LAST_CALL_MINUTES"
[ "$DRAIN_LAST_CALL_MINUTES" -gt 0 ] || { echo "DRAIN_LAST_CALL_MINUTES must be at least 1"; exit 1; }
# What the drain, apt and the reboot need: the cap, the last call, the Plan's drain step (10m), 2h.
BUDGET_MINUTES=$(( DRAIN_CAP_HOURS * 60 + DRAIN_LAST_CALL_MINUTES + 10 + 120 ))

# upgrade.sh writes this before it reboots the node: this pod is the run after the reboot.
if [ -f "/host/var/lib/system-upgrade/done-${SYSTEM_UPGRADE_PLAN_NAME}-${SYSTEM_UPGRADE_PLAN_LATEST_HASH}" ]; then
  echo "already patched for this plan hash: nothing to do"
  exit 0
fi

healthy() {
  # Two steps: a failed kubectl must not read as "nothing is NotReady".
  nodes=$(kubectl get nodes -l node-role.kubernetes.io/control-plane \
    -o jsonpath='{range .items[*]}{.metadata.name}={.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}') \
    || { echo "could not list the control-plane nodes"; return 1; }
  notready=$(printf '%s\n' "$nodes" | grep -v '=True$' | grep .)
  if [ -n "$notready" ]; then
    echo "control-plane nodes not Ready: $notready"
    return 1
  fi
  expected=$(printf '%s\n' "$nodes" | grep -c '=True$')
  # Asked through any running etcd pod. --cluster checks every member that has started; the member
  # count catches what that can't see: a member that is gone, or one that was added and never
  # started. Losing one more than that would cost the quorum.
  for pod in $(kubectl -n kube-system get pods -l component=etcd -o name); do
    kubectl -n kube-system exec "$pod" -- $ETCDCTL endpoint health --cluster || continue
    members=$(kubectl -n kube-system exec "$pod" -- $ETCDCTL member list -w json) || continue
    # etcd leaves isLearner out when it is false
    voters=$(printf '%s' "$members" | jq '[.members[] | select(.isLearner != true)] | length') || continue
    # compared as text: an empty answer must not pass
    if [ "$voters" != "$expected" ]; then
      echo "etcd has ${voters:-no} voting members for $expected control-plane nodes"
      return 1
    fi
    return 0
  done
  echo "etcd: not every member is healthy"
  return 1
}

wait_for_etcd() {
  etcd_deadline=$(( $(date +%s) + ETCD_WAIT_MINUTES * 60 ))
  until healthy; do
    if [ "$(date +%s)" -ge "$etcd_deadline" ]; then
      echo "etcd or the control plane still unhealthy after ${ETCD_WAIT_MINUTES}m: stopping here"
      exit 1
    fi
    echo "waiting for etcd and the control plane, next check in 60s"
    sleep 60
  done
}

# Prints the seconds left before the Job's activeDeadlineSeconds, nothing when it has none; fails
# when it can't be read.
job_seconds_left() {
  ns=$(cat /var/run/secrets/kubernetes.io/serviceaccount/namespace) || return 1
  job=$(kubectl -n "$ns" get pod "$SYSTEM_UPGRADE_POD_NAME" \
        -o jsonpath='{.metadata.ownerReferences[?(@.kind=="Job")].name}') || return 1
  [ -n "$job" ] || return 1
  j=$(kubectl -n "$ns" get job "$job" -o json) || return 1
  printf '%s' "$j" | jq -r 'if .spec.activeDeadlineSeconds and .status.startTime
    then (.status.startTime | fromdateiso8601) + .spec.activeDeadlineSeconds - now | floor
    else empty end'
}

# the controller's own pods are left alone, as in its drain step
drain() {
  kubectl drain "$SYSTEM_UPGRADE_NODE_NAME" --pod-selector='!upgrade.cattle.io/controller' \
    --ignore-daemonsets --delete-emptydir-data --force "$@"
}

capped_drain() {
  echo "draining: budgets and each pod's own grace period count for ${DRAIN_CAP_HOURS}h"
  end=$(( $(date +%s) + DRAIN_CAP_HOURS * 3600 ))
  # a drain also fails on a single API error: only the clock ends this stage
  while left=$(( end - $(date +%s) )); [ "$left" -gt 0 ]; do
    drain --timeout="${left}s" && return 0
    sleep 30
  done
  echo "cap reached: budgets no longer count, and what is left has ${DRAIN_LAST_CALL_MINUTES}m"
  drain --disable-eviction --timeout="${DRAIN_LAST_CALL_MINUTES}m" && return 0
  echo "still not empty: the drain step removes what is left"
}

# 1. The gate.
wait_for_etcd
# A Job killed by its deadline in the middle of apt is the worst place to stop.
until left=$(job_seconds_left); do
  echo "could not read this Job's deadline, retrying in 60s"
  sleep 60
done
if [ -n "$left" ] && [ "$left" -lt $(( BUDGET_MINUTES * 60 )) ]; then
  echo "only $(( left / 60 ))m left before the Job deadline, less than the ${BUDGET_MINUTES}m that the drain,"
  echo "apt and the reboot can need: not starting. Raise jobActiveDeadlineSecs."
  exit 1
fi

# 2. The drain.
capped_drain

# 3. The node is empty now, and goes down next.
echo "drained: checking etcd and the control planes again before the node goes down"
wait_for_etcd
exit 0

#!/bin/sh
# The gate before a node is touched: the Plan's window is open, etcd and every control plane are
# healthy, and the Job has enough time left. Run by prepare.sh.
set -u
ETCDCTL="etcdctl --command-timeout=30s --dial-timeout=10s \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key"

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
    if [ "$voters" -ne "$expected" ]; then
      echo "etcd has $voters voting members for $expected control-plane nodes"
      return 1
    fi
    return 0
  done
  echo "etcd: not every member is healthy"
  return 1
}

# Measured in time, not checks: with a member down each check can take minutes (exec timeouts).
ETCD_WAIT_MINUTES="${ETCD_WAIT_MINUTES:-120}"
wait_for_etcd() {
  etcd_deadline=$(( $(date +%s) + ETCD_WAIT_MINUTES * 60 ))
  until healthy; do
    if [ "$(date +%s)" -ge "$etcd_deadline" ]; then
      echo "etcd or the control plane still unhealthy after ${ETCD_WAIT_MINUTES}m; not touching this node"
      exit 1
    fi
    echo "waiting for etcd and the control plane, next check in 60s"
    sleep 60
  done
}

# Drain, apt and the reboot must fit in what is left of the Job's activeDeadlineSeconds: a Job
# killed by its deadline in the middle of apt is the worst place to stop. Prints the seconds left,
# nothing when the Job has no deadline; fails when it can't be read.
DISRUPTION_BUDGET_MINUTES="${DISRUPTION_BUDGET_MINUTES:-180}"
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

DIR=$(dirname "$0")
. "$DIR/window.sh"
if already_patched; then
  echo "already patched for this plan hash: nothing to wait for"
  exit 0
fi

# The etcd wait can outlast the window, so the window is checked again after it.
while :; do
  wait_for_window
  wait_for_etcd
  if ! in_window; then
    echo "the window closed while waiting ($WINDOW_DESC)"
  elif ! left=$(job_seconds_left); then
    echo "could not read this Job's deadline, retrying in 60s"
    sleep 60
  elif [ -n "$left" ] && [ "$left" -lt $(( DISRUPTION_BUDGET_MINUTES * 60 )) ]; then
    echo "only $(( left / 60 ))m left before the Job deadline, less than DISRUPTION_BUDGET_MINUTES"
    echo "(${DISRUPTION_BUDGET_MINUTES}m) for drain, apt and reboot: not starting. Raise jobActiveDeadlineSecs."
    exit 1
  else
    exit 0
  fi
done

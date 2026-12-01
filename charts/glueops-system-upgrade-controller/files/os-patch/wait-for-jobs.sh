#!/bin/sh
set -u
DIR=$(dirname "$0")
NODE="$SYSTEM_UPGRADE_NODE_NAME"
# Per-client settings come from the Plan's prepare.envs.
WAIT_TIMEOUT_HOURS="${WAIT_TIMEOUT_HOURS:-40}"   # give up (node stays cordoned) after this
POLL_SECONDS="${POLL_SECONDS:-300}"
BLOCKING_LABEL="${BLOCKING_LABEL:-gluekube.io/drain-blocking}"   # non-Job pods with <label>=true block too
SUC_NAMESPACE="${SUC_NAMESPACE:-glueops-core-system-upgrade-controller}"  # SUC's own pods never block

. "$DIR/window.sh"
. "$DIR/lock.sh"
if already_patched; then
  echo "already patched for this plan hash, node is back after the reboot: nothing to wait for"
  release_lock
  exit 0
fi

# This node's turn can come outside the window (the node before it finished late). Wait for the
# window before cordoning, so the node keeps taking pods until then.
wait_for_window

# Stop new pods landing here while we wait.
kubectl cordon "$NODE" || exit 1

# kubectl jsonpath needs the dots in a label key escaped: gluekube\.io/drain-blocking
LABEL_PATH=$(printf '%s' "$BLOCKING_LABEL" | sed 's/\./\\./g')

# The deadline is kept on the host, one file per Plan hash, so a retried pod (the Job's backoff, or
# the run after the reboot) carries on with the same deadline instead of starting a fresh wait.
STATE=/host/var/lib/system-upgrade
SINCE="$STATE/wait-since-${SYSTEM_UPGRADE_PLAN_NAME}-${SYSTEM_UPGRADE_PLAN_LATEST_HASH}"
mkdir -p "$STATE" || exit 1
if [ ! -s "$SINCE" ]; then
  rm -f "$STATE/wait-since-${SYSTEM_UPGRADE_PLAN_NAME}-"*   # earlier rounds of this Plan
  date +%s > "$SINCE" || exit 1
fi
deadline=$(( $(cat "$SINCE") + WAIT_TIMEOUT_HOURS * 3600 ))
echo "waiting since $(date -u -d "@$(cat "$SINCE")" 2>/dev/null || cat "$SINCE"), giving up after ${WAIT_TIMEOUT_HOURS}h"
while :; do
  # namespace|owner kinds|blocking label, one line per pod still running or pending here.
  # The kubectl call must succeed: an API error must not look like "no blocking pods".
  if ! list=$(kubectl get pods -A \
      --field-selector "spec.nodeName=$NODE,status.phase!=Succeeded,status.phase!=Failed" \
      -o jsonpath="{range .items[*]}{.metadata.namespace}|{.metadata.ownerReferences[*].kind}|{.metadata.labels.${LABEL_PATH}}{\"\n\"}{end}"); then
    echo "could not list pods on $NODE, retrying in 60s"
    sleep 60
    continue
  fi
  n=$(printf '%s\n' "$list" | awk -F'|' -v ns="$SUC_NAMESPACE" '
    $1 != ns && ($2 ~ /(^| )Job( |$)/ || $3 == "true") { c++ }
    END { print c + 0 }')

  [ "$n" -eq 0 ] && break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "$n blocking pods still on $NODE after ${WAIT_TIMEOUT_HOURS}h; leaving it cordoned (see README: When a Job fails)"
    exit 1
  fi
  echo "$n blocking pods on $NODE, next check in ${POLL_SECONDS}s"
  sleep "$POLL_SECONDS"
done

echo "no blocking pods left on $NODE"
# check-etcd.sh waits for the window again (the Jobs may have run past it, and the node stays
# cordoned until the next one), then for etcd and the lock shared with the masters Plan.
exec sh "$DIR/check-etcd.sh"


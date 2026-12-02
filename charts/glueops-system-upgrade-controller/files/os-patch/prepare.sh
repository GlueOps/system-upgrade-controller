#!/bin/sh
# The Plan's prepare step: the gate (check-etcd.sh), then the drain, with a hard cap.
#
#   1. For DRAIN_CAP_HOURS: a normal drain. PodDisruptionBudgets are honoured and each pod has its
#      own terminationGracePeriodSeconds.
#   2. Then DRAIN_LAST_CALL without budgets: what is left gets SIGTERM, if it had none yet.
#   3. Then the Plan's own drain step, which waits for nothing, and upgrade.sh.
set -u
DIR=$(dirname "$0")
DRAIN_CAP_HOURS="${DRAIN_CAP_HOURS:-24}"
DRAIN_LAST_CALL="${DRAIN_LAST_CALL:-10m}"
case "$DRAIN_CAP_HOURS" in
  ''|*[!0-9]*) echo "DRAIN_CAP_HOURS must be a whole number of hours, got '$DRAIN_CAP_HOURS'"; exit 1 ;;
esac

sh "$DIR/check-etcd.sh" || exit 1
. "$DIR/window.sh"
if already_patched; then
  exit 0
fi

# the controller's own pods are left alone, as in its drain step
drain() {
  kubectl drain "$SYSTEM_UPGRADE_NODE_NAME" --pod-selector='!upgrade.cattle.io/controller' \
    --ignore-daemonsets --delete-emptydir-data --force "$@"
}

echo "draining: budgets and each pod's own grace period count for ${DRAIN_CAP_HOURS}h"
end=$(( $(date +%s) + DRAIN_CAP_HOURS * 3600 ))
# a drain also fails on a single API error: only the clock ends this stage
while left=$(( end - $(date +%s) )); [ "$left" -gt 0 ]; do
  drain --timeout="${left}s" && exit 0
  sleep 30
done
echo "cap reached: budgets no longer count, and what is left has $DRAIN_LAST_CALL"
drain --disable-eviction --timeout="$DRAIN_LAST_CALL" && exit 0
echo "still not empty: the drain step does not wait for what is left"
exit 0

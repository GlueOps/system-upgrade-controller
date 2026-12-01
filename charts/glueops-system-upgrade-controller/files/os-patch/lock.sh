# Sourced by the prepare scripts. One node at a time across BOTH Plans.
#
# `exclusive: true` only keeps two SUC Jobs off the same node, and each Plan's `concurrency: 1` only
# counts its own nodes: on their own, a master and a worker can be drained and rebooted together.
# Before its drain, every node takes the Lease os-patch-lock in the SUC namespace.
#
# The holder releases it on the run after its reboot. Otherwise (no reboot needed, or the run after
# the reboot never came) the lock counts as free once the holder is done or given up on:
#   - it is held for LOCK_GRACE_SECONDS after being taken (SUC cordons the node right after), then
#   - it stays held while the holder node is cordoned and does not carry its Plan's done label
#     (plan.upgrade.cattle.io/<plan>=<hash>, set by SUC when the Job succeeds).
# So a failed Job (node left cordoned) keeps the lock: no other node is touched until someone looks.
# Uncordoning that node (README: When a Job fails) releases it.

LOCK_NAME=os-patch-lock
LOCK_GRACE_SECONDS="${LOCK_GRACE_SECONDS:-900}"
LOCK_POLL_SECONDS="${LOCK_POLL_SECONDS:-60}"

_lock_ns() { cat /var/run/secrets/kubernetes.io/serviceaccount/namespace; }

# $1: the Lease as JSON. 0: held by another node (LOCK_WHY says why). 1: free or ours.
# 2: can't tell (API error): treated as held.
_lock_held() {
  holder=$(printf '%s' "$1" | jq -r '.spec.holderIdentity // ""')
  [ -n "$holder" ] || return 1
  [ "$holder" = "$SYSTEM_UPGRADE_NODE_NAME" ] && return 1
  at=$(printf '%s' "$1" | jq -r '.metadata.annotations["gluekube.io/acquired-at"] // "0"')
  plan=$(printf '%s' "$1" | jq -r '.metadata.annotations["gluekube.io/plan"] // ""')
  hash=$(printf '%s' "$1" | jq -r '.metadata.annotations["gluekube.io/hash"] // ""')
  if [ $(( $(date +%s) - at )) -lt "$LOCK_GRACE_SECONDS" ]; then
    LOCK_WHY="$holder ($plan) took it less than ${LOCK_GRACE_SECONDS}s ago"
    return 0
  fi
  # --ignore-not-found: a deleted node prints nothing (free); an API error fails (can't tell).
  node=$(kubectl get node "$holder" --ignore-not-found -o json) || return 2
  [ -n "$node" ] || return 1
  done_hash=$(printf '%s' "$node" | jq -r --arg k "plan.upgrade.cattle.io/$plan" '.metadata.labels[$k] // ""')
  cordoned=$(printf '%s' "$node" | jq -r '.spec.unschedulable // false')
  if [ "$cordoned" = true ] && [ "$done_hash" != "$hash" ]; then
    LOCK_WHY="$holder ($plan) is cordoned and not done yet"
    return 0
  fi
  return 1
}

# Take the lock once if it is free. Creating or replacing with the resourceVersion just read makes
# it atomic: if another node took it in between, the API refuses and we try again later.
try_lock() {
  ns=$(_lock_ns) || return 1
  cur=$(kubectl -n "$ns" get lease "$LOCK_NAME" --ignore-not-found -o json) || return 1
  if [ -n "$cur" ]; then
    _lock_held "$cur"
    case $? in
      0) echo "waiting for the lock: $LOCK_WHY, next check in ${LOCK_POLL_SECONDS}s"; return 1 ;;
      2) echo "waiting for the lock: could not read the holder node"; return 1 ;;
    esac
  else
    cur=$(jq -n --arg ns "$ns" --arg name "$LOCK_NAME" \
      '{apiVersion: "coordination.k8s.io/v1", kind: "Lease", metadata: {name: $name, namespace: $ns}, spec: {}}')
  fi
  new=$(printf '%s' "$cur" | jq \
    --arg n "$SYSTEM_UPGRADE_NODE_NAME" --arg p "$SYSTEM_UPGRADE_PLAN_NAME" \
    --arg h "$SYSTEM_UPGRADE_PLAN_LATEST_HASH" --arg t "$(date +%s)" '
    .spec.holderIdentity = $n
    | .metadata.annotations = ((.metadata.annotations // {}) + {
        "gluekube.io/plan": $p, "gluekube.io/hash": $h, "gluekube.io/acquired-at": $t})')
  if printf '%s' "$cur" | jq -e '.metadata.resourceVersion' >/dev/null; then
    printf '%s' "$new" | kubectl replace -f - >/dev/null
  else
    printf '%s' "$new" | kubectl create -f - >/dev/null
  fi
}

acquire_lock() {
  until try_lock; do sleep "$LOCK_POLL_SECONDS"; done
  echo "took the lock ($LOCK_NAME): no other node is being patched"
}

# Best effort: if it fails, the rules above free the lock anyway.
release_lock() {
  ns=$(_lock_ns) || return 0
  cur=$(kubectl -n "$ns" get lease "$LOCK_NAME" --ignore-not-found -o json) || return 0
  [ -n "$cur" ] || return 0
  [ "$(printf '%s' "$cur" | jq -r '.spec.holderIdentity // ""')" = "$SYSTEM_UPGRADE_NODE_NAME" ] || return 0
  printf '%s' "$cur" | jq 'del(.spec.holderIdentity)' | kubectl replace -f - >/dev/null \
    && echo "released the lock ($LOCK_NAME)"
  return 0
}

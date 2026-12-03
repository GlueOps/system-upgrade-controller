#!/bin/sh
# The Plan's upgrade step, run on the host (chroot /host): hold, apt-get dist-upgrade, reboot. The pod that reboots
# the node is lost with it; the Job's next pod finds the marker and reports success, so the
# controller labels and uncordons the node and moves on.
set -eu
# Per-client settings come from the Plan's upgrade.envs (chroot keeps the environment).
HOLD_PACKAGES="${HOLD_PACKAGES:-}"     # extra packages to freeze, space-separated
STATE=/var/lib/system-upgrade
MARK="$STATE/done-${SYSTEM_UPGRADE_PLAN_NAME}-${SYSTEM_UPGRADE_PLAN_LATEST_HASH}"
BOOT_ID=$(cat "${BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}")
# Never upgraded by a patch round: Kubernetes and the container runtime move with the cluster.
BASE_HOLDS="kubeadm kubelet kubectl containerd.io docker-ce docker-ce-cli docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras"
mkdir -p "$STATE"

# The marker holds the boot it was written in. Still in that boot: the reboot did not happen
# (it failed, or the pod was replaced first), so do it now. Any other boot: the node is back.
if [ -f "$MARK" ]; then
  # an empty marker is one that could not be written (a full disk): the reboot did not happen either
  if [ ! -s "$MARK" ] || [ "$(cat "$MARK")" = "$BOOT_ID" ]; then
    echo "patched for this plan hash but not rebooted yet: rebooting"
    reboot
    sleep infinity
  fi
  echo "already patched for this plan hash ($MARK), node is back: done"
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
# needrestart: only list services using outdated libraries, never restart them (containerd and
# kubelet included). The reboot below picks up the new libraries instead.
export NEEDRESTART_MODE=l
APT="-o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef"

# The host's own apt timers can hold a lock for minutes, and most apt and dpkg commands fail on a
# held lock at once instead of waiting.
RETRIES="${RETRIES:-10}"
RETRY_SECONDS="${RETRY_SECONDS:-60}"
retry() {
  n=1
  until "$@"; do
    [ "$n" -lt "$RETRIES" ] || { echo "giving up after $n tries: $*"; return 1; }
    n=$((n + 1))
    echo "failed, try $n of $RETRIES in ${RETRY_SECONDS}s: $*"
    sleep "$RETRY_SECONDS"
  done
}

# Finish anything an interrupted earlier run left half-configured. Without the force options a
# changed config file asks a question nobody answers, and fails every time. dpkg cannot finish
# every such state (a half-installed package that another depends on): that is not fatal here,
# apt repairs it below.
retry dpkg --force-confold --force-confdef --configure -a ||
  echo "dpkg could not configure everything: apt will try to repair it"

# One line per match: a package installed for two architectures, or a pattern, gives several.
installed() {
  dpkg-query -W -f '${db:Status-Status}\n' "$1" 2>/dev/null | grep -qx installed
}

# Client holds: release packages dropped from the list (never GlueKube's own), hold the rest.
touch "$STATE/client-holds"
still_held=""
for p in $(cat "$STATE/client-holds"); do
  case " $HOLD_PACKAGES $BASE_HOLDS " in
    *" $p "*) ;;
    # a release that fails (a lock, a package that is gone) is tried again at the next round
    *) apt-mark unhold "$p" || still_held="$still_held $p" ;;
  esac
done
# A hold that fails stops the run: a dist-upgrade takes whatever is not held.
for p in $BASE_HOLDS $HOLD_PACKAGES; do
  if installed "$p"; then
    retry apt-mark hold "$p"
  else
    echo "not installed, nothing to hold: $p"
  fi
done
echo "$HOLD_PACKAGES$still_held" > "$STATE/client-holds"

# Error-Mode=any: a source that can't be fetched (no network, bad mirror) fails the run. By default
# apt-get update exits 0 with stale lists, and the node would be marked patched with nothing new.
retry apt-get $APT -o APT::Update::Error-Mode=any update

# Repair what an interrupted run left broken, then every pending update from every repository on
# the node, held packages apart.
retry apt-get -y $APT --fix-broken install
retry apt-get -y $APT dist-upgrade
retry apt-get -y $APT autoremove

# Always reboot, changed or not: the node is already drained, so it costs little, and it is the
# only way to be sure that nothing keeps running on an old kernel or library. Packages may also
# have changed outside this script since the last boot. Under chroot the libc6 postinst never asks
# for a reboot (ischroot is true), most library packages never ask, and NEEDRESTART_MODE=l restarts
# nothing.

# One marker per Plan: an older one would make a hash that comes back look already done.
rm -f "$STATE/done-${SYSTEM_UPGRADE_PLAN_NAME}-"* "$STATE/draining-since-${SYSTEM_UPGRADE_PLAN_NAME}-"*
echo "$BOOT_ID" > "$MARK.new"
mv "$MARK.new" "$MARK"
sync
echo "rebooting"
reboot
# Don't exit: a finished Job would let the controller start the next node while this one goes down.
sleep infinity

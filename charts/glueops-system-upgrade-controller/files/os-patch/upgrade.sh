#!/bin/sh
# The Plan's upgrade step, run on the host (chroot /host): hold, apt, reboot. The pod that reboots
# the node is lost with it; the Job's next pod finds the marker and reports success, so the
# controller labels and uncordons the node and moves on.
set -eu
# Per-client settings come from the Plan's upgrade.envs (chroot keeps the environment).
PATCH_MODE="${PATCH_MODE:-full}"       # full: apt-get dist-upgrade.  security: unattended-upgrade, security pockets only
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
  if [ "$(cat "$MARK")" = "$BOOT_ID" ]; then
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
# changed config file asks a question nobody answers, and fails every time.
retry dpkg --force-confold --force-confdef --configure -a

# What is installed now, to list afterwards what this run changed.
dpkg-query -W -f '${Package}:${Architecture} ${Version} ${db:Status-Status}\n' | sort > "$STATE/pkgs-before"

installed() {
  [ "$(dpkg-query -W -f '${db:Status-Status}' "$1" 2>/dev/null)" = installed ]
}

# Client holds: release packages dropped from the list (never GlueKube's own), hold the rest.
touch "$STATE/client-holds"
for p in $(cat "$STATE/client-holds"); do
  case " $HOLD_PACKAGES $BASE_HOLDS " in
    *" $p "*) ;;
    *) apt-mark unhold "$p" || true ;;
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
echo "$HOLD_PACKAGES" > "$STATE/client-holds"

# Error-Mode=any: a source that can't be fetched (no network, bad mirror) fails the run. By default
# apt-get update exits 0 with stale lists, and the node would be marked patched with nothing new.
retry apt-get $APT -o APT::Update::Error-Mode=any update

case "$PATCH_MODE" in
  security)
    # unattended-upgrade, not a grep of `apt list --upgradable`: that only shows the candidate's
    # pocket, so a security fix superseded by a newer -updates build was skipped. unattended-upgrade
    # installs the newest version from an allowed origin and leaves held packages alone.
    # It takes no -o options, so it gets a private copy of the host's apt config with the origins
    # forced to the security pockets. The host's own files (and its own timers) are not touched.
    if ! command -v unattended-upgrade >/dev/null 2>&1; then
      echo "PATCH_MODE=security needs the unattended-upgrades package on the host"
      exit 1
    fi
    conf="$STATE/apt-security"
    rm -rf "$conf"
    mkdir -p "$conf/parts"
    cp /etc/apt/apt.conf.d/* "$conf/parts/" 2>/dev/null || true
    cat > "$conf/parts/zz-gluekube-os-patch" <<'EOF'
#clear Unattended-Upgrade::Allowed-Origins;
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Allowed-Origins {
  "${distro_id}:${distro_codename}-security";
  "${distro_id}ESMApps:${distro_codename}-apps-security";
  "${distro_id}ESM:${distro_codename}-infra-security";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::OnlyOnACPower "false";
Unattended-Upgrade::Skip-Updates-On-Metered-Connections "false";
Unattended-Upgrade::Remove-Unused-Dependencies "false";
Unattended-Upgrade::Remove-New-Unused-Dependencies "false";
Dpkg::Options { "--force-confdef"; "--force-confold"; };
EOF
    # APT_CONFIG is read before the parts directory, so it can point apt at the copy.
    printf 'Dir::Etc::parts "%s/parts/";\n' "$conf" > "$conf/apt.conf"
    export APT_CONFIG="$conf/apt.conf"
    retry unattended-upgrade -v
    unset APT_CONFIG
    ;;
  full)
    apt-get -y $APT dist-upgrade
    ;;
  *)
    echo "unknown PATCH_MODE '$PATCH_MODE' (security|full)"
    exit 1
    ;;
esac
apt-get -y $APT autoremove

# Always reboot, changed or not: the node is already drained, so it costs little, and it is the
# only way to be sure that nothing keeps running on an old kernel or library. Packages may also
# have changed outside this script since the last boot. Under chroot the libc6 postinst never asks
# for a reboot (ischroot is true), most library packages never ask, and NEEDRESTART_MODE=l restarts
# nothing.
dpkg-query -W -f '${Package}:${Architecture} ${Version} ${db:Status-Status}\n' | sort > "$STATE/pkgs-after"
echo "package lines changed by this run: $(diff "$STATE/pkgs-before" "$STATE/pkgs-after" | grep -c '^[<>]' || true)"
diff "$STATE/pkgs-before" "$STATE/pkgs-after" | grep '^>' | cut -c3- || true

# One marker per Plan: an older one would make a hash that comes back look already done.
rm -f "$STATE/done-${SYSTEM_UPGRADE_PLAN_NAME}-"*
echo "$BOOT_ID" > "$MARK"
sync
echo "rebooting"
reboot
# Don't exit: a finished Job would let the controller start the next node while this one goes down.
sleep infinity

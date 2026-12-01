#!/bin/sh
set -eu
# Per-client settings come from the Plan's upgrade.envs (chroot keeps the environment).
PATCH_MODE="${PATCH_MODE:-security}"   # security: unattended-upgrade, security pockets only.  full: apt-get dist-upgrade
HOLD_PACKAGES="${HOLD_PACKAGES:-}"     # extra packages to freeze, space-separated
STATE=/var/lib/system-upgrade
MARK="$STATE/done-${SYSTEM_UPGRADE_PLAN_NAME}-${SYSTEM_UPGRADE_PLAN_LATEST_HASH}"
BASE_HOLDS="kubeadm kubelet kubectl containerd.io docker-ce docker-ce-cli docker-buildx-plugin docker-compose-plugin"
mkdir -p "$STATE"

# Run after the reboot: report success so SUC labels and uncordons the node and moves on.
if [ -f "$MARK" ]; then
  echo "already patched for this plan hash ($MARK), node is back: done"
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
# needrestart: only list services using outdated libraries, never restart them (containerd and
# kubelet included). The reboot below picks up the new libraries instead.
export NEEDRESTART_MODE=l
APT="-o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef"

# Finish anything an interrupted earlier run left half-configured.
dpkg --configure -a

# What is installed now, to tell afterwards whether apt changed anything.
dpkg-query -W -f '${Package}:${Architecture} ${Version} ${db:Status-Status}\n' | sort > "$STATE/pkgs-before"

# Client holds: release packages dropped from the list (never GlueKube's own), hold the rest.
touch "$STATE/client-holds"
for p in $(cat "$STATE/client-holds"); do
  case " $HOLD_PACKAGES $BASE_HOLDS " in
    *" $p "*) ;;
    *) apt-mark unhold "$p" || true ;;
  esac
done
for p in $HOLD_PACKAGES; do
  apt-mark hold "$p" || echo "warning: could not hold $p"
done
echo "$HOLD_PACKAGES" > "$STATE/client-holds"

# Error-Mode=any: a source that can't be fetched (no network, bad mirror) fails the run. By default
# apt-get update exits 0 with stale lists, and the node would be marked patched with nothing new.
apt-get $APT -o APT::Update::Error-Mode=any update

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
    APT_CONFIG="$conf/apt.conf" unattended-upgrade -v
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

# Reboot whenever apt changed anything, not only when /var/run/reboot-required says so. Under
# chroot the libc6 postinst never asks (ischroot is true), most library packages (OpenSSL included)
# never ask, and NEEDRESTART_MODE=l restarts nothing: without a reboot, running services keep the
# old, vulnerable libraries. The node is already drained, so a reboot costs little.
dpkg-query -W -f '${Package}:${Architecture} ${Version} ${db:Status-Status}\n' | sort > "$STATE/pkgs-after"
changed=$(diff "$STATE/pkgs-before" "$STATE/pkgs-after" | grep -c '^[<>]' || true)

touch "$MARK"
sync
if [ "$changed" -gt 0 ] || [ -f /var/run/reboot-required ]; then
  echo "rebooting: $changed package lines changed"
  diff "$STATE/pkgs-before" "$STATE/pkgs-after" | grep '^>' | cut -c3- || true
  cat /var/run/reboot-required.pkgs 2>/dev/null || true
  reboot
  # Don't exit: a finished Job would let SUC start the next node while this one goes down.
  sleep infinity
fi
echo "nothing changed, no reboot needed"
exit 0


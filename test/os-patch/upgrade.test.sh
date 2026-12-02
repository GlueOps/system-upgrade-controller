#!/bin/sh
# upgrade.sh with apt, dpkg and reboot replaced by stubs. Runs in ubuntu:24.04 (dash), as on a node.
. /repo/test/os-patch/lib.sh
SCRIPT=/repo/charts/glueops-system-upgrade-controller/files/os-patch/upgrade.sh
MARK=/var/lib/system-upgrade/done-os-patch-hash1

setup() {
  reset
  echo boot-1 > "$T/boot_id"
  printf 'kubelet:amd64 1.35.5 installed\nlibssl3:amd64 3.0 installed\n' > "$T/pkgs"
  printf 'kubelet\ncontainerd.io\nlibssl3\n' > "$T/installed"
  stub apt-get 'case "$*" in *dist-upgrade*) echo "libssl3:amd64 3.1 installed" >> /t/pkgs ;; esac'
  stub apt-mark
  stub dpkg
  stub dpkg-query 'case "$*" in *db:Status-Status}\ *) for p; do :; done; grep -qx "$p" /t/installed && printf installed ;; *) cat /t/pkgs ;; esac'
  stub unattended-upgrade 'echo "APT_CONFIG=${APT_CONFIG:-unset}" >> /t/calls'
  stub reboot
  stub sleep
  stub sync
}

run() {
  env PATH="$T/bin:$PATH" BOOT_ID_FILE="$T/boot_id" RETRY_SECONDS=1 \
    SYSTEM_UPGRADE_PLAN_NAME=os-patch SYSTEM_UPGRADE_PLAN_LATEST_HASH=hash1 "$@" sh "$SCRIPT" > "$T/out" 2>&1
}

echo "a first run patches, marks and reboots"
setup; run; rc=$?
expect_rc "$rc" 0 "exits 0 after the stubbed reboot"
expect_called '^dpkg --force-confold --force-confdef --configure -a$' "finishes half-configured packages without prompts"
expect_called '^apt-mark hold kubelet$' "holds an installed Kubernetes package"
expect_called '^apt-mark hold containerd.io$' "holds the container runtime"
expect_not_called '^apt-mark hold docker-ce$' "does not try to hold a package that is not installed"
expect_called 'dist-upgrade' "runs the dist-upgrade"
expect_called '^reboot' "reboots"
[ "$(cat "$MARK" 2>/dev/null)" = boot-1 ] && ok "the marker holds the boot it was written in" || bad "the marker holds the boot it was written in"

echo "a hold that cannot be set stops the run before apt upgrades anything"
setup; echo 99 > "$T/fail/apt-mark"; run RETRIES=2; rc=$?
expect_fail "$rc" "fails"
expect_not_called 'dist-upgrade' "no dist-upgrade"
expect_not_called '^reboot' "no reboot"
[ ! -e "$MARK" ] && ok "no marker" || bad "no marker"

echo "a lock held for a while is waited for"
setup; echo 2 > "$T/fail/apt-mark"; echo 1 > "$T/fail/dpkg"; run; rc=$?
expect_rc "$rc" 0 "succeeds after retries"
expect_called 'dist-upgrade' "goes on to the dist-upgrade"

echo "the run after the reboot reports success and touches nothing"
setup; echo boot-0 > "$MARK"; run; rc=$?
expect_rc "$rc" 0 "exits 0"
expect_not_called '^apt-get' "no apt"
expect_not_called '^reboot' "no reboot"

echo "a marker from this boot means the reboot never happened: reboot now"
setup; echo boot-1 > "$MARK"; run; rc=$?
expect_called '^reboot' "reboots"
expect_not_called '^apt-get' "no apt"

echo "a reboot that fails is not reported as patched"
setup; echo 1 > "$T/fail/reboot"; run; rc=$?
expect_fail "$rc" "the run fails"
: > "$T/calls"; run; rc=$?
expect_called '^reboot' "the next run reboots again"
expect_not_called 'dist-upgrade' "and does not patch twice"

echo "an older marker of the same Plan is removed"
setup; echo boot-0 > /var/lib/system-upgrade/done-os-patch-oldhash; run
[ ! -e /var/lib/system-upgrade/done-os-patch-oldhash ] && ok "old marker gone" || bad "old marker gone"

echo "extra holds from the Plan, and dropped ones released"
setup; echo "libssl3 curl" > /var/lib/system-upgrade/client-holds; run HOLD_PACKAGES=libssl3
expect_called '^apt-mark hold libssl3$' "holds the extra package"
expect_called '^apt-mark unhold curl$' "releases a package dropped from the list"
expect_not_called '^apt-mark unhold kubelet$' "never releases a Kubernetes package"

echo "security mode uses unattended-upgrade with its private apt config"
setup; run PATCH_MODE=security; rc=$?
expect_rc "$rc" 0 "exits 0"
expect_called '^APT_CONFIG=/var/lib/system-upgrade/apt-security/apt.conf$' "unattended-upgrade sees the private config"
expect_not_called 'dist-upgrade' "no dist-upgrade"

echo "an unknown mode fails before the reboot"
setup; run PATCH_MODE=everything; rc=$?
expect_fail "$rc" "fails"
expect_not_called '^reboot' "no reboot"

finish

#!/bin/sh
# upgrade.sh with apt, dpkg and reboot replaced by stubs. Runs in ubuntu:24.04 (dash), as on a node.
. /repo/test/os-patch/lib.sh
SCRIPT=/repo/charts/glueops-system-upgrade-controller/files/os-patch/upgrade.sh
MARK=/var/lib/system-upgrade/done-os-patch-hash1

setup() {
  reset
  echo boot-1 > "$T/boot_id"
  printf 'kubeadm\nkubelet\nkubectl\ncontainerd.io\nlibssl3\n' > "$T/installed"
  # /t/fail/apt-get-<word> holds how many times the calls that contain that word fail
  stub apt-get '
echo "apt-get env DEBIAN_FRONTEND=${DEBIAN_FRONTEND:-} NEEDRESTART_MODE=${NEEDRESTART_MODE:-}" >> /t/calls
for w in update install dist-upgrade autoremove; do case "$*" in *" $w"*)
  f="/t/fail/apt-get-$w"; if [ -s "$f" ] && [ "$(cat "$f")" -gt 0 ]; then echo $(( $(cat "$f") - 1 )) > "$f"; exit 100; fi ;;
esac; done; exit 0'
  stub apt-mark
  stub dpkg
  # one "installed" line per architecture the package is installed for
  stub dpkg-query 'for p; do :; done; n=$(grep -cx "$p" /t/installed); while [ "$n" -gt 0 ]; do echo installed; n=$((n - 1)); done'
  stub reboot
  stub sleep
  stub sync
}

run() {
  env PATH="$T/bin:$PATH" BOOT_ID_FILE="$T/boot_id" RETRY_SECONDS=1 \
    SYSTEM_UPGRADE_PLAN_NAME=os-patch SYSTEM_UPGRADE_PLAN_LATEST_HASH=hash1 "$@" sh "$SCRIPT" > "$T/out" 2>&1
}

echo "a first run holds, patches, marks and reboots"
setup; run; rc=$?
expect_rc "$rc" 0 "exits 0 after the stubbed reboot"
expect_called '^dpkg --force-confold --force-confdef --configure -a$' "finishes half-configured packages without prompts"
for p in kubeadm kubelet kubectl containerd.io; do
  expect_called "^apt-mark hold $p\$" "holds $p"
done
expect_not_called '^apt-mark hold docker-ce$' "does not try to hold a package that is not installed"
expect_called '^apt-get .*APT::Update::Error-Mode=any update$' "the update refuses stale package lists"
expect_called '^apt-get -y .*--force-confold .*dist-upgrade$' "runs the dist-upgrade, unattended and keeping changed config files"
expect_called '^apt-get env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l$' "apt asks no questions and restarts no services"
expect_called '^reboot' "reboots, although no package changed"
[ "$(tail -1 "$T/calls")" = "sleep infinity" ] && ok "then waits for the node to go down instead of finishing" || bad "then waits for the node to go down instead of finishing (last call: $(tail -1 "$T/calls"))"
[ "$(cat "$MARK" 2>/dev/null)" = boot-1 ] && ok "the marker holds the boot it was written in" || bad "the marker holds the boot it was written in"
[ ! -e "$MARK.new" ] && ok "and was written in one step" || bad "and was written in one step"

echo "on a node with Docker, its packages are held too; and the state directory need not exist"
setup; printf 'docker-ce\ndocker-ce-cli\ndocker-buildx-plugin\ndocker-compose-plugin\ndocker-ce-rootless-extras\n' >> "$T/installed"
rm -rf /var/lib/system-upgrade; run; rc=$?
expect_rc "$rc" 0 "exits 0 on a node that was never patched"
for p in docker-ce docker-ce-cli docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras; do
  expect_called "^apt-mark hold $p\$" "holds $p"
done

echo "a step that keeps failing is tried RETRIES times, then fails the run"
setup; echo 99 > "$T/fail/apt-get-update"; run RETRIES=10; rc=$?
expect_fail "$rc" "fails"
[ "$(grep -c '^apt-get .* update$' "$T/calls")" = 10 ] && ok "after 10 tries" || bad "after 10 tries (got $(grep -c '^apt-get .* update$' "$T/calls"))"
expect_not_called 'dist-upgrade' "and nothing is patched"

echo "an interrupted earlier run that dpkg cannot finish is repaired by apt, not fatal"
setup; echo 99 > "$T/fail/dpkg"; run RETRIES=2; rc=$?
expect_rc "$rc" 0 "the run goes on"
expect_called '^apt-get -y .*--fix-broken install$' "apt repairs"
[ "$(grep -n -- '--fix-broken install$' "$T/calls" | head -1 | cut -d: -f1)" -lt "$(grep -n 'dist-upgrade$' "$T/calls" | head -1 | cut -d: -f1)" ] && ok "before the dist-upgrade" || bad "before the dist-upgrade"
expect_called '^reboot' "and the node is patched and rebooted"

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

for step in update install dist-upgrade autoremove; do
  echo "apt-get $step failing means no marker and no reboot"
  setup; echo 99 > "$T/fail/apt-get-$step"; run RETRIES=2; rc=$?
  expect_fail "$rc" "the run fails"
  expect_not_called '^reboot' "no reboot"
  [ ! -e "$MARK" ] && ok "no marker" || bad "no marker"
  echo "apt-get $step failing once is tried again"
  setup; echo 1 > "$T/fail/apt-get-$step"; run; expect_rc $? 0 "succeeds"
  expect_called '^reboot' "reboots"
done

echo "the run after the reboot reports success and touches nothing"
setup; echo boot-0 > "$MARK"; run; rc=$?
expect_rc "$rc" 0 "exits 0"
expect_not_called '^apt-get' "no apt"
expect_not_called '^reboot' "no reboot"

echo "a marker from this boot means the reboot never happened: reboot now"
setup; echo boot-1 > "$MARK"; run; rc=$?
expect_called '^reboot' "reboots"
[ "$(tail -1 "$T/calls")" = "sleep infinity" ] && ok "and waits for the node to go down" || bad "and waits for the node to go down"
expect_not_called '^apt-get' "no apt"

echo "an empty marker, from a disk that was full, is not taken for a reboot"
setup; : > "$MARK"; run; rc=$?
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
setup; echo "libssl3 curl kubelet" > /var/lib/system-upgrade/client-holds; run HOLD_PACKAGES=libssl3
expect_called '^apt-mark hold libssl3$' "holds the extra package"
expect_called '^apt-mark unhold curl$' "releases a package dropped from the list"
expect_not_called '^apt-mark unhold kubelet$' "never releases a Kubernetes package, even if it was listed once"
[ "$(cat /var/lib/system-upgrade/client-holds)" = libssl3 ] && ok "remembers the extra holds for the next round" || bad "remembers the extra holds for the next round (got: $(cat /var/lib/system-upgrade/client-holds))"

echo "a release that fails is tried again at the next round"
setup; echo "curl" > /var/lib/system-upgrade/client-holds
stub apt-mark 'case "$1" in unhold) exit 100 ;; esac'; run; expect_rc $? 0 "the round goes on"
grep -qw curl /var/lib/system-upgrade/client-holds && ok "still remembered" || bad "still remembered"

echo "the start of the drain is forgotten once the node is patched"
setup; echo 1 > /var/lib/system-upgrade/draining-since-os-patch-hash1; run
[ ! -e /var/lib/system-upgrade/draining-since-os-patch-hash1 ] && ok "removed" || bad "removed"

echo "a package installed for two architectures is still held"
setup; printf 'libc6\nlibc6\n' >> "$T/installed"; run HOLD_PACKAGES=libc6
expect_called '^apt-mark hold libc6$' "holds it"

finish

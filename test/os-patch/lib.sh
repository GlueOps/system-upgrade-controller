# Shared by the test scripts: stubs first in PATH, a log of what was called, and assertions.
# Each stub fails as many times as the number in /t/fail/<name> says, then succeeds.
set -u
T=/t
fails=0

reset() {
  rm -rf "$T" /var/lib/system-upgrade /host
  mkdir -p "$T/fail" "$T/bin" /var/lib/system-upgrade /host/var/lib
  ln -s /var/lib/system-upgrade /host/var/lib/system-upgrade
  : > "$T/calls"
  echo 1000000 > "$T/clock"
}

# $1: name, rest: body run after the call is logged and the failure count is checked
stub() {
  name=$1; shift
  {
    echo '#!/bin/sh'
    echo "echo \"$name \$*\" >> $T/calls"
    echo "if [ -s $T/fail/$name ]; then n=\$(cat $T/fail/$name); if [ \"\$n\" -gt 0 ]; then echo \$((n - 1)) > $T/fail/$name; exit 1; fi; fi"
    printf '%s\n' "$@"
  } > "$T/bin/$name"
  chmod +x "$T/bin/$name"
}

ok() { echo "  ok: $1"; }
bad() { echo "  FAILED: $1"; fails=$((fails + 1)); }
called() { grep -q -- "$1" "$T/calls"; }
expect_called() { if called "$1"; then ok "$2"; else bad "$2 (no call matching: $1)"; fi; }
expect_not_called() { if called "$1"; then bad "$2 (unexpected call matching: $1)"; else ok "$2"; fi; }
expect_rc() { if [ "$1" -eq "$2" ]; then ok "$3"; else bad "$3 (exit $1, expected $2)"; fi; }
expect_fail() { if [ "$1" -ne 0 ]; then ok "$2"; else bad "$2 (exit 0, expected a failure)"; fi; }
finish() { if [ "$fails" -gt 0 ]; then echo "$fails assertion(s) failed"; exit 1; fi; echo "all passed"; }

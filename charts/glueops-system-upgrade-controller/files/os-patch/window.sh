# Sourced by the prepare scripts (check-etcd.sh, wait-for-jobs.sh).
#
# SUC checks a Plan's window only before the first node of a round: every later node starts as soon
# as the one before it is done, at any hour. wait_for_window holds a node until its Plan's window is
# open, so drains and reboots only start inside it. The window is read from the Plan on every check
# (an edit applies at once, no copy to keep in sync) and follows SUC's own rules (kured timewindow):
#   - today (in timeZone) must be one of days, and
#   - startTime <= now <= endTime; when startTime > endTime the window runs over midnight.
# A step that has started carries on past the end of the window.

WINDOW_POLL_SECONDS="${WINDOW_POLL_SECONDS:-300}"

# upgrade.sh writes this just before it reboots the node. When it exists this pod is the run after
# the reboot: nothing left to wait for, and the node (cordoned) must not wait for another window.
already_patched() {
  [ -f "/host/var/lib/system-upgrade/done-${SYSTEM_UPGRADE_PLAN_NAME}-${SYSTEM_UPGRADE_PLAN_LATEST_HASH}" ]
}

# "09:00", "09:00:30" or "9" -> seconds since midnight. SUC also takes 12h forms ("3pm"): not here.
_window_seconds() {
  case "$1" in
    [0-9]|[0-9][0-9]) h=$1; m=0; s=0 ;;
    [0-9]:[0-9][0-9]|[0-9][0-9]:[0-9][0-9]) h=${1%%:*}; m=${1#*:}; s=0 ;;
    [0-9]:[0-9][0-9]:[0-9][0-9]|[0-9][0-9]:[0-9][0-9]:[0-9][0-9])
      h=${1%%:*}; s=${1##*:}; m=${1#*:}; m=${m%:*} ;;
    *) return 1 ;;
  esac
  # Leading zeros would be read as octal ("08").
  h=${h#0}; m=${m#0}; s=${s#0}; h=${h:-0}; m=${m:-0}; s=${s:-0}
  [ "$h" -le 23 ] && [ "$m" -le 59 ] && [ "$s" -le 59 ] || return 1
  echo $(( h * 3600 + m * 60 + s ))
}

_window_day() {
  case "$1" in
    su|sun|sunday|0) echo 0 ;;   mo|mon|monday|1) echo 1 ;;    tu|tue|tuesday|2) echo 2 ;;
    we|wed|wednesday|3) echo 3 ;; th|thu|thursday|4) echo 4 ;; fr|fri|friday|5) echo 5 ;;
    sa|sat|saturday|6) echo 6 ;;  *) return 1 ;;
  esac
}

# Returns 0 inside the window (or when the Plan has none), 1 outside, 2 on a window this script
# can't read (fail rather than guess), 3 when the Plan can't be read (retry). Sets WINDOW_DESC.
in_window() {
  ns=$(cat /var/run/secrets/kubernetes.io/serviceaccount/namespace 2>/dev/null) || return 3
  # Two steps: in a pipe a failed kubectl would give jq no input, which reads as "no window".
  plan=$(kubectl -n "$ns" get plan "$SYSTEM_UPGRADE_PLAN_NAME" -o json) || return 3
  w=$(printf '%s' "$plan" | jq -r '.spec.window // empty
      | [(.days // [] | join(" ")), .startTime // "", .endTime // "", .timeZone // ""] | join("|")') \
    || return 3
  if [ -z "$w" ]; then WINDOW_DESC="no window"; return 0; fi
  IFS='|' read -r days start end tz <<EOF
$w
EOF
  WINDOW_DESC="$days $start-$end ${tz:-UTC}"

  start_s=$(_window_seconds "$start") && end_s=$(_window_seconds "$end") \
    || { echo "window: can't read startTime '$start' / endTime '$end' (use HH:MM)"; return 2; }
  # The prepare image has no time zone data, and busybox date silently falls back to UTC on an
  # unknown zone. Use the host's zoneinfo file, and fail if it isn't there.
  case "$tz" in
    ""|UTC|Local) zone=UTC0 ;;
    *) zone="/host/usr/share/zoneinfo/$tz"
       [ -f "$zone" ] || { echo "window: time zone '$tz' not found on the host ($zone)"; return 2; } ;;
  esac

  # Weekday (0 = Sunday) and time of day, in the window's time zone.
  # shellcheck disable=SC2046 # split into the four fields on purpose
  set -- $(TZ="$zone" date '+%w %H %M %S')
  today=$1; h=${2#0}; m=${3#0}; s=${4#0}
  now_s=$(( ${h:-0} * 3600 + ${m:-0} * 60 + ${s:-0} ))

  day_ok=1
  for d in $(printf '%s' "$days" | tr 'A-Z' 'a-z'); do
    n=$(_window_day "$d") || { echo "window: can't read day '$d'"; return 2; }
    [ "$n" -eq "$today" ] && day_ok=0
  done
  [ "$day_ok" -eq 0 ] || return 1

  if [ "$start_s" -le "$end_s" ]; then
    [ "$now_s" -ge "$start_s" ] && [ "$now_s" -le "$end_s" ]
  else
    # Over midnight, as SUC does it: before endTime counts as inside, so does after startTime.
    [ "$now_s" -le "$end_s" ] || [ "$now_s" -ge "$start_s" ]
  fi
}

wait_for_window() {
  while :; do
    in_window; rc=$?
    case "$rc" in
      0) echo "inside the window ($WINDOW_DESC)"; return 0 ;;
      1) echo "outside the window ($WINDOW_DESC), next check in ${WINDOW_POLL_SECONDS}s"
         sleep "$WINDOW_POLL_SECONDS" ;;
      2) exit 1 ;;
      *) echo "could not read Plan $SYSTEM_UPGRADE_PLAN_NAME, retrying in 60s"; sleep 60 ;;
    esac
  done
}

#!/usr/bin/env bash
#
# What a test that boots systemd in a container owes the machine it runs on. Sourced, never run.
#
# A container given the host's devices (--privileged, --device, a capability, /dev or /sys mounted
# in) runs its own udev and logind against the real seat: every device of the host is sent through
# udev again, the desktop session of whoever sits at the machine is closed, and its displays freeze.
# That happened twice on 2026-12-05. So every container line of a script that sources this goes
# through the `podman` below, which refuses such a line before anything starts, and through no
# other engine: docker's daemon is root. And the session on the machine's seat is written down
# before the test and read again after it, so a test that touched it fails by name instead of
# passing over a desktop it ended.
#
#   . scripts/host-guard.sh
#   host_guard_begin
#   ... podman run -d --systemd=always IMAGE /sbin/init ...
#   host_guard_end || exit 1

host_guard_refuse() {
  printf 'REFUSED: %s. A container that reaches the devices of this machine ends its desktop session; see scripts/host-guard.sh\n' "$1" >&2
  exit 3
}

# Whether one argument of a container line hands the container something of the host's.
host_guard_reaches_host() {
  case "$1" in
    --privileged|--privileged=*|--cap-add|--cap-add=*|--device|--device=*) return 0 ;;
    --pid=host|--ipc=host|--uts=host|--cgroupns=host|--userns=host|--network=host|--net=host) return 0 ;;
    /dev|/dev:*|/dev/*:*|/sys|/sys:*|/sys/*:*|/run/udev*|/run/systemd*|/run/dbus*) return 0 ;;
    *=/dev|*=/dev:*|*=/dev/*|*=/sys|*=/sys:*|*=/sys/*|*=/run/udev*|*=/run/systemd*|*=/run/dbus*) return 0 ;;
    *src=/dev*|*source=/dev*|*src=/sys*|*source=/sys*) return 0 ;;
  esac
  return 1
}

podman() {
  local argument
  [ "$(id -u)" -ne 0 ] || host_guard_refuse "podman as root"
  for argument in "$@"; do
    if host_guard_reaches_host "$argument"; then host_guard_refuse "podman $argument"; fi
  done
  command podman "$@"
}

docker() { host_guard_refuse "docker, whose daemon runs as root"; }

# The sessions on the machine's own seat with the process that leads each, as one line. Empty on
# a machine with no seat or no logind (a build server), which compares equal to itself.
host_guard_seat() {
  command -v loginctl >/dev/null 2>&1 || return 0
  local session
  for session in $(loginctl list-sessions --no-legend 2>/dev/null | awk '$4 == "seat0" { print $1 }' | sort); do
    printf '%s:%s ' "$session" "$(loginctl show-session "$session" -p Leader --value 2>/dev/null)"
  done
}

host_guard_begin() {
  HOST_GUARD_SEAT="$(host_guard_seat)"
  HOST_GUARD_SINCE="$(date '+%Y-%m-%d %H:%M:%S')"
}

# Fails, loudly, when the seat's sessions are not the ones the test started beside.
host_guard_end() {
  local now
  now="$(host_guard_seat)"
  [ "$now" = "${HOST_GUARD_SEAT-$now}" ] && return 0
  printf '\nFAIL  THE DESKTOP SESSION OF THIS MACHINE CHANGED DURING THE TEST\n      before: %s\n      after:  %s\n      since:  %s (journalctl -b --since "%s" | grep -E "sddm-helper|Removed session|udev")\n' \
    "${HOST_GUARD_SEAT:-none}" "${now:-none}" "$HOST_GUARD_SINCE" "$HOST_GUARD_SINCE" >&2
  return 1
}

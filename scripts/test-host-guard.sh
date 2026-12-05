#!/usr/bin/env bash
#
# Proves scripts/host-guard.sh without starting a container: every line that would hand a
# container the host's devices is refused before the engine is reached, an ordinary line reaches
# it untouched, docker is refused outright, and a seat whose session changed between the two
# readings fails the test that was running. The engine and logind are stand-ins on PATH.
#
#   scripts/test-host-guard.sh

# shellcheck disable=SC2016
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASSED=0
FAILED=0

pass() { PASSED=$(( PASSED + 1 )); printf 'ok    %s\n' "$1"; }
flunk() { FAILED=$(( FAILED + 1 )); printf 'FAIL  %s\n' "$1"; }

mkdir -p "$WORK/bin"
printf '#!/bin/sh\necho "$@" >> "%s/reached"\n' "$WORK" > "$WORK/bin/podman"
printf '#!/bin/sh\necho "$@" >> "%s/reached"\n' "$WORK" > "$WORK/bin/docker"
cat > "$WORK/bin/loginctl" <<EOF
#!/bin/sh
case "\$1" in
  list-sessions) cat "$WORK/sessions" ;;
  show-session) cat "$WORK/leader" ;;
esac
EOF
chmod +x "$WORK/bin/podman" "$WORK/bin/docker" "$WORK/bin/loginctl"

# Runs one container line under the guard, in a shell of its own because a refusal exits.
guarded() {
  PATH="$WORK/bin:$PATH" bash -c '. "$1/scripts/host-guard.sh"; shift; "$@"' guard "$ROOT" "$@" 2>/dev/null
}

refused() {
  local name="$1"
  shift
  : > "$WORK/reached"
  guarded "$@"
  if [ "$?" -eq 3 ] && [ ! -s "$WORK/reached" ]; then pass "refused: $name"; else flunk "refused: $name"; fi
}

refused "--privileged" podman run -d --privileged image /sbin/init
refused "--privileged=true" podman run -d --privileged=true image /sbin/init
refused "a capability" podman run -d --cap-add SYS_ADMIN image /sbin/init
refused "a host device" podman run -d --device /dev/dri/card0 image /sbin/init
refused "the host's process ids" podman run -d --pid=host image /sbin/init
refused "the host's cgroups" podman run -d --cgroupns=host image /sbin/init
refused "/dev mounted in" podman run -d -v /dev:/dev image /sbin/init
refused "/sys mounted in" podman run -d -v /sys:/sys:rw image /sbin/init
refused "/sys mounted in by --mount" podman run -d --mount type=bind,src=/sys,dst=/sys image /sbin/init
refused "the host's udev socket" podman run -d --volume=/run/udev:/run/udev image /sbin/init
refused "docker" docker run -d image /sbin/init

: > "$WORK/reached"
if guarded podman run -d --name test --systemd=always image /sbin/init &&
  grep -qx -- 'run -d --name test --systemd=always image /sbin/init' "$WORK/reached"; then
  pass "an unprivileged systemd container reaches podman as written"
else
  flunk "an unprivileged systemd container reaches podman as written"
fi

# Reads the seat, lets `$1` happen to it, and reads it again.
seat_after() {
  PATH="$WORK/bin:$PATH" bash -c '. "$1/scripts/host-guard.sh"; host_guard_begin; eval "$2"; host_guard_end' guard "$ROOT" "$1" 2>"$WORK/said"
}

printf '     3 1000 marcus seat0 1498 user tty1 no -\n    12 1000 marcus -     2201 manager -   no -\n' > "$WORK/sessions"
echo 1498 > "$WORK/leader"
if seat_after true; then pass "a seat left alone passes"; else flunk "a seat left alone passes"; fi

if seat_after "printf '     9 1000 marcus seat0 7731 user tty1 no -\n' > '$WORK/sessions'; echo 7731 > '$WORK/leader'"; then
  flunk "a session that was replaced fails the test"
elif grep -q 'DESKTOP SESSION OF THIS MACHINE CHANGED' "$WORK/said" && grep -q 'before: 3:1498' "$WORK/said"; then
  pass "a session that was replaced fails the test"
else
  flunk "a session that was replaced fails the test"
fi

printf '     3 1000 marcus seat0 1498 user tty1 no -\n' > "$WORK/sessions"
echo 1498 > "$WORK/leader"
if seat_after ": > '$WORK/sessions'"; then
  flunk "a session that was closed fails the test"
else
  pass "a session that was closed fails the test"
fi

: > "$WORK/sessions"
if seat_after true; then pass "a machine with no seat passes"; else flunk "a machine with no seat passes"; fi

if grep -nE -- '--privileged|(^|[^a-z-])docker( |$)' "$ROOT/scripts/test-rename.sh" | grep -v '^[0-9]*:#' >/dev/null; then
  flunk "test-rename.sh has no privileged line and no docker line"
else
  pass "test-rename.sh has no privileged line and no docker line"
fi
if grep -q '^\. "\$ROOT/scripts/host-guard.sh"' "$ROOT/scripts/test-rename.sh"; then
  pass "test-rename.sh runs under the guard"
else
  flunk "test-rename.sh runs under the guard"
fi

printf '\n%s passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]

#!/usr/bin/env bash
#
# Moves a real install from claude-bridge to tailscode-server, end to end, in a throwaway systemd
# container: the 1.51.0 installer from its tag sets a machine up the way every machine from before
# the rename is, that machine is pointed at the release in dist/ instead of the published one, and
# its own server is asked to update. Everything after that is the machine's own doing: the kept
# installer takes the release packed under the former name, the server restarts into it, hands the
# install to its move, and comes back as tailscode-server.
#
#   scripts/package-release.sh && scripts/test-rename.sh [--takes-it-back] [DIST]
#
# --takes-it-back gives the machine a runner that refuses to start from the new folder, and checks
# that the move puts everything back, three times, and then leaves the server running under its
# former name on the new version.
#
# Needs podman without root, the network (the 1.51.0 release comes from GitHub) and a dist/ built
# on this machine. The container has no privileges on the machine it runs on, and must never be
# given any: a privileged container running systemd sends every device of its host through udev
# again, which ends the desktop session of whoever is sitting at it. scripts/host-guard.sh holds
# the script to that: every container line goes through its `podman`, which refuses root and
# anything of the host's handed in, and the run fails if the session on the machine's seat is not
# the one it started beside. Inside, the install belongs to root, the one user whose own service
# manager such a container can run. The prepared image is kept between runs;
# `podman rmi localhost/tailscode-rename-base` removes it.

# shellcheck disable=SC2016
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT/scripts/host-guard.sh"
host_guard_begin
TAKES_BACK=""
DIST="$ROOT/dist"
for argument in "$@"; do
  case "$argument" in
    --takes-it-back) TAKES_BACK="1" ;;
    *) DIST="$argument" ;;
  esac
done

IMAGE="${RENAME_IMAGE:-docker.io/library/archlinux:base}"
PREPARED="localhost/tailscode-rename-base"
NAME="tailscode-rename-$$"
FROM="1.51.0"
PASSWORD="end-to-end"
PORT=4098
PASSED=0
FAILED=0

VERSION="$(sed -n 's/^## \([0-9][0-9.]*\).*/\1/p' "$ROOT/CHANGELOG.md" | head -1)"
[ -f "$DIST/claude-bridge-$VERSION-linux-$(uname -m).tar.gz" ] || {
  printf 'no release %s for this machine in %s; run scripts/package-release.sh first\n' "$VERSION" "$DIST" >&2
  exit 2
}

cleanup() {
  podman rm -f "$NAME" >/dev/null 2>&1 || true
  host_guard_end || exit 1
}
trap cleanup EXIT

pass() { PASSED=$(( PASSED + 1 )); printf 'ok    %s\n' "$1"; }
flunk() { FAILED=$(( FAILED + 1 )); printf 'FAIL  %s\n' "$1"; }

root() { podman exec "$NAME" bash -c "$1"; }

user() {
  podman exec -w /root -e HOME=/root -e USER=root \
    -e XDG_RUNTIME_DIR=/run/user/0 -e DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/0/bus \
    "$NAME" bash -c "$1"
}

check() {
  local name="$1"
  shift
  if user "$1" >/dev/null 2>&1; then pass "$name"; else flunk "$name"; fi
}

# Asks until the answer is yes or the seconds run out.
eventually() {
  local seconds="$1" waited=0
  shift
  until user "$1" >/dev/null 2>&1; do
    waited=$(( waited + 3 ))
    [ "$waited" -lt "$seconds" ] || return 1
    sleep 3
  done
}

answers='curl -fsS --max-time 3 -u claude:'"$PASSWORD"' http://127.0.0.1:'"$PORT"'/health'
serves() { printf 'curl -fsS --max-time 5 -u claude:%s "http://127.0.0.1:%s/update?check=false" | grep -q "\\"version\\":\\"%s\\""' "$PASSWORD" "$PORT" "$1"; }

# The image with what the machine needs besides systemd: python for the stand-in release server
# and the classic D-Bus daemon, which starts in a container where dbus-broker does not. Nothing in
# it looks at hardware: udev and the consoles are masked, since the container has no devices.
prepare() {
  podman image exists "$PREPARED" && return 0
  podman run --name "$NAME-prepare" "$IMAGE" bash -c '
    pacman -Syu --noconfirm python >/dev/null 2>&1 &&
    pacman -Rdd --noconfirm dbus-broker-units >/dev/null 2>&1 &&
    pacman -S --noconfirm dbus-daemon-units >/dev/null 2>&1 &&
    systemctl mask systemd-firstboot.service systemd-homed.service systemd-resolved.service \
      systemd-udevd.service systemd-udevd-control.socket systemd-udevd-kernel.socket \
      systemd-udev-trigger.service getty.target console-getty.service >/dev/null 2>&1
    ' >/dev/null 2>&1 && podman commit "$NAME-prepare" "$PREPARED" >/dev/null 2>&1
  podman rm -f "$NAME-prepare" >/dev/null 2>&1
  podman image exists "$PREPARED"
}

# Brings the user's own service manager up, which is what lingering does at boot on a machine.
session() {
  local waited=0
  until root 'busctl status >/dev/null 2>&1'; do
    waited=$(( waited + 1 ))
    [ "$waited" -lt 60 ] || return 1
    sleep 1
  done
  root 'loginctl enable-linger root >/dev/null 2>&1; systemctl start user@0.service'
  eventually 60 'systemctl --user is-system-running | grep -Eq "running|degraded"'
}

boot() {
  prepare || { echo "the container image could not be prepared"; exit 1; }
  podman run -d --name "$NAME" --systemd=always "$PREPARED" /sbin/init >/dev/null || exit 1
  session || { echo "no user session in the container"; exit 1; }
}

boot

user "curl -fsSL https://raw.githubusercontent.com/guitaripod/tailscode-server/$FROM/install.sh | BRIDGE_RELEASE_BASE=https://github.com/guitaripod/tailscode-server/releases/download/$FROM BRIDGE_PASSWORD=$PASSWORD bash" >/dev/null 2>&1
eventually 60 "$answers"
check "a $FROM machine: installed by its own installer, serving as claude-bridge.service" \
  "systemctl --user is-active claude-bridge.service && $(serves "$FROM") && test -x ~/.claude-bridge/bin/claude-bridge && test ! -e ~/.tailscode-server"

user 'echo kept > ~/.claude-bridge/keepsake.txt; echo "export BRIDGE_APNS_KEY=$HOME/.claude-bridge/AuthKey_TEST.p8" >> ~/.claude-bridge/config.env'
user 'mkdir -p ~/.config/systemd/user/claude-bridge.service.d && printf "[Service]\nEnvironment=ADDED_FROM_OUTSIDE=1\n" > ~/.config/systemd/user/claude-bridge.service.d/outside.conf && systemctl --user daemon-reload'
if [ -n "$TAKES_BACK" ]; then
  user 'sed -i "2i case \"\$0\" in */.tailscode-server/*) exit 1 ;; esac" ~/.claude-bridge/run.sh'
fi

podman cp "$DIST" "$NAME:/srv/release" >/dev/null
root "printf '%s\n' '$VERSION' > /srv/release/latest.txt; chmod -R a+rX /srv/release"
user 'systemd-run --user --quiet --unit fake-release python3 -m http.server 8099 --bind 127.0.0.1 --directory /srv/release'
eventually 120 "curl -fsS --max-time 3 http://127.0.0.1:8099/latest.txt" || { echo "the release this test serves in the container never answered"; exit 1; }
user 'sed -i "s|\"base\":\"[^\"]*\"|\"base\":\"http://127.0.0.1:8099\"|" ~/.claude-bridge/install.json && systemctl --user restart claude-bridge.service'
eventually 60 "$answers"
eventually 60 "curl -fsS --max-time 10 -u claude:$PASSWORD 'http://127.0.0.1:$PORT/update?check=now' | grep -q '\"latestVersion\":\"$VERSION\"'"
check "a $FROM machine: sees $VERSION where it was installed from" \
  "curl -fsS -u claude:$PASSWORD 'http://127.0.0.1:$PORT/update' | grep -q '\"updateAvailable\":true'"

user "curl -fsS -X POST -u claude:$PASSWORD http://127.0.0.1:$PORT/update" >/dev/null 2>&1

if [ -z "$TAKES_BACK" ]; then
  eventually 240 "systemctl --user is-active tailscode-server.service && test ! -e ~/.config/systemd/user/claude-bridge.service && test ! -e ~/.tailscode-server/move.json && $answers" ||
    flunk "the move did not finish in four minutes"
  check "moved: the server answers as tailscode-server.service on $VERSION, with the password it had" \
    "systemctl --user is-active tailscode-server.service && systemctl --user is-enabled tailscode-server.service && $(serves "$VERSION")"
  check "moved: the former service is gone and nothing is left to start it" \
    "! systemctl --user is-active claude-bridge.service && ! systemctl --user is-enabled claude-bridge.service && test ! -e ~/.config/systemd/user/claude-bridge.service"
  check "moved: the folder is the server's own and the former path is a link to it" \
    'test -L ~/.claude-bridge && test "$(readlink ~/.claude-bridge)" = "$HOME/.tailscode-server" && test "$(cat ~/.claude-bridge/keepsake.txt)" = kept'
  check "moved: the program carries its own name, answers to it, and still shows the code by the path it used to have" \
    "test \"\$(~/.tailscode-server/bin/tailscode-server --version)\" = 'tailscode-server $VERSION' && test -L ~/.tailscode-server/bin/claude-bridge && ~/.claude-bridge/bin/claude-bridge pair --link-only --any-host | grep -q '^tailscode://connect'"
  check "moved: the runner starts the program by its new name from the new folder, and is still the installer's own" \
    'grep -Fxq "exec \"$HOME/.tailscode-server/bin/tailscode-server\"" ~/.tailscode-server/run.sh && test "$(sha256sum ~/.tailscode-server/run.sh | cut -d" " -f1)" = "$(cat ~/.tailscode-server/run.sh.sha)"'
  check "moved: the settings name the new folder" \
    'grep -Fxq "export BRIDGE_APNS_KEY=$HOME/.tailscode-server/AuthKey_TEST.p8" ~/.tailscode-server/config.env'
  check "moved: the unit starts the runner in the new folder" \
    'grep -Fxq "ExecStart=$HOME/.tailscode-server/run.sh" ~/.config/systemd/user/tailscode-server.service'
  check "moved: what was added to the unit from outside holds under the new name" \
    'systemctl --user show tailscode-server.service -p Environment | grep -q ADDED_FROM_OUTSIDE=1 && test ! -e ~/.config/systemd/user/claude-bridge.service.d'
  check "moved: nothing the install wrote still says the former name" \
    '! grep -r "claude-bridge" ~/.tailscode-server/run.sh ~/.tailscode-server/config.env ~/.tailscode-server/install.json ~/.config/systemd/user/tailscode-server.service'
  check "moved: the server finds its own files in the new folder" \
    "curl -fsS -u claude:$PASSWORD 'http://127.0.0.1:$PORT/update?check=false' | grep -q '\"manager\":\"systemd\"' && test -f ~/.tailscode-server/install.sh && test \"\$(sha256sum ~/.tailscode-server/install.sh | cut -d' ' -f1)\" = \"\$(cat ~/.tailscode-server/install.sh.sha256)\""
  check "moved: the update it was is told as finished, not as failed" \
    "curl -fsS -u claude:$PASSWORD 'http://127.0.0.1:$PORT/update?check=false' | grep -Eq '\"phase\":\"(idle|succeeded)\"'"
  check "moved: the move left no job of its own behind" \
    'test -z "$(systemctl --user list-units --all --no-legend "tailscode-server-rename*")" && test ! -e ~/.tailscode-server/move.plist'

  user "sed -i 's|\"base\":\"[^\"]*\"|\"base\":\"http://127.0.0.1:8099\"|' ~/.tailscode-server/install.json && systemctl --user restart tailscode-server.service"
  eventually 60 "$answers"
  user "BRIDGE_STATE_DIR=\$HOME/.tailscode-server BRIDGE_RELEASE_BASE=http://127.0.0.1:8099 bash ~/.tailscode-server/install.sh --update" >/dev/null 2>&1
  eventually 60 "$answers"
  check "moved: its kept installer updates it in place under its own name" \
    "systemctl --user is-active tailscode-server.service && $(serves "$VERSION") && test -L ~/.tailscode-server/bin/claude-bridge && grep -Fq 'downloading the latest tailscode-server' ~/.tailscode-server/update.log && test ! -e ~/.config/systemd/user/claude-bridge.service"

  podman restart "$NAME" >/dev/null
  session
  eventually 90 "$answers" || flunk "after a reboot nothing answered"
  check "after a reboot: tailscode-server.service starts by itself and is the only one" \
    "systemctl --user is-active tailscode-server.service && ! systemctl --user is-active claude-bridge.service && $(serves "$VERSION")"
else
  eventually 600 'grep -q "\"attempts\":3" ~/.claude-bridge/move.json && ! grep -q "\"pid\"" ~/.claude-bridge/move.json' ||
    flunk "the move did not give up in ten minutes"
  eventually 180 "systemctl --user is-active claude-bridge.service && $answers"
  check "taken back: the server answers as claude-bridge.service on $VERSION" \
    "systemctl --user is-active claude-bridge.service && systemctl --user is-enabled claude-bridge.service && $(serves "$VERSION")"
  check "taken back: the folder, the program and the unit are where they were" \
    'test -d ~/.claude-bridge && test ! -L ~/.claude-bridge && test ! -e ~/.tailscode-server && test -x ~/.claude-bridge/bin/claude-bridge && test ! -e ~/.claude-bridge/bin/tailscode-server && grep -Fxq "ExecStart=$HOME/.claude-bridge/run.sh" ~/.config/systemd/user/claude-bridge.service && test "$(cat ~/.claude-bridge/keepsake.txt)" = kept'
  check "taken back: the settings still name the former folder" \
    'grep -Fxq "export BRIDGE_APNS_KEY=$HOME/.claude-bridge/AuthKey_TEST.p8" ~/.claude-bridge/config.env && grep -q "guitaripod/claude-bridge\|127.0.0.1:8099" ~/.claude-bridge/install.json'
  check "taken back: no service under the new name is left" \
    '! systemctl --user is-active tailscode-server.service && ! systemctl --user is-enabled tailscode-server.service && test ! -e ~/.config/systemd/user/tailscode-server.service && test ! -e ~/.config/systemd/user/tailscode-server.service.d'
  check "taken back: what was added to the unit from outside still holds" \
    'systemctl --user show claude-bridge.service -p Environment | grep -q ADDED_FROM_OUTSIDE=1'
  check "taken back: the reason is written down and the server stops trying for this version" \
    'grep -q "\"reason\":\"the server did not come up under tailscode-server.service\"" ~/.claude-bridge/move.json'
  user 'systemctl --user restart claude-bridge.service'
  eventually 30 "$answers"
  sleep 10
  check "taken back: a restart after three tries serves at once and tries no fourth" \
    "$answers && grep -q '\"attempts\":3' ~/.claude-bridge/move.json && test ! -e ~/.tailscode-server"
fi

[ "$FAILED" -eq 0 ] || {
  printf '\n--- what the machine said ---\n'
  user 'journalctl --user --no-pager -n 40 2>/dev/null; cat ~/.claude-bridge/move.json 2>/dev/null; ls -la ~ ~/.config/systemd/user 2>/dev/null; grep -rn "claude-bridge" ~/.claude-bridge/run.sh ~/.claude-bridge/install.json ~/.config/systemd/user/*.service 2>/dev/null; grep -n "^#\|APNS" ~/.claude-bridge/config.env' 2>&1 | tail -80
}
printf '\n%s passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]

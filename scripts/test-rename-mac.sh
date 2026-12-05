#!/usr/bin/env bash
#
# Moves a real install from claude-bridge to tailscode-server on a Mac, end to end: what
# scripts/test-rename.sh does in a container, done over ssh on a throwaway macOS machine with
# launchd as the service manager.
#
#   scripts/package-release.sh && scripts/test-rename-mac.sh [--takes-it-back] user@host [DIST]
#
# The machine at user@host is installed over and moved for real, so it must be one nobody keeps
# anything on: a virtual machine cloned for this and deleted after (`tart clone`, `tart run
# --no-graphics`, `tart ip`). It has to be logged in at its desktop, which is where a launch agent
# lives, reachable by key, with curl and python3, and able to reach GitHub for the 1.51.0 release.

# shellcheck disable=SC2016,SC2029
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TAKES_BACK=""
HOST=""
DIST="$ROOT/dist"
for argument in "$@"; do
  case "$argument" in
    --takes-it-back) TAKES_BACK="1" ;;
    *@*) HOST="$argument" ;;
    *) DIST="$argument" ;;
  esac
done
[ -n "$HOST" ] || { printf 'usage: scripts/test-rename-mac.sh [--takes-it-back] user@host [DIST]\n' >&2; exit 2; }

FROM="1.51.0"
PASSWORD="end-to-end"
PORT=4098
FORMER="com.guitaripod.claude-bridge"
OWN="com.guitaripod.tailscode-server"
PASSED=0
FAILED=0
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=10)

VERSION="$(sed -n 's/^## \([0-9][0-9.]*\).*/\1/p' "$ROOT/CHANGELOG.md" | head -1)"
[ -f "$DIST/claude-bridge-$VERSION-darwin-arm64.tar.gz" ] || {
  printf 'no release %s for a Mac in %s; run scripts/package-release.sh first\n' "$VERSION" "$DIST" >&2
  exit 2
}

pass() { PASSED=$(( PASSED + 1 )); printf 'ok    %s\n' "$1"; }
flunk() { FAILED=$(( FAILED + 1 )); printf 'FAIL  %s\n' "$1"; }

user() { "${SSH[@]}" "$HOST" "bash -c $(printf '%q' "$1")"; }

check() {
  if user "$2" >/dev/null 2>&1; then pass "$1"; else flunk "$1"; fi
}

eventually() {
  local seconds="$1" waited=0
  until user "$2" >/dev/null 2>&1; do
    waited=$(( waited + 3 ))
    [ "$waited" -lt "$seconds" ] || return 1
    sleep 3
  done
}

answers="curl -fsS --max-time 3 -u claude:$PASSWORD http://127.0.0.1:$PORT/health"
serves() { printf 'curl -fsS --max-time 5 -u claude:%s "http://127.0.0.1:%s/update?check=false" | grep -q "\\"version\\":\\"%s\\""' "$PASSWORD" "$PORT" "$1"; }
runs() { printf 'launchctl print gui/$(id -u)/%s 2>/dev/null | grep -q "state = running"' "$1"; }
loaded() { printf 'launchctl print gui/$(id -u)/%s >/dev/null 2>&1' "$1"; }

user 'launchctl print gui/$(id -u) >/dev/null 2>&1' || { echo "nobody is logged in at that Mac's desktop, so it has no launch agents"; exit 1; }
user 'test ! -e ~/.claude-bridge && test ! -e ~/.tailscode-server' || { echo "that Mac already has an install; this is for a throwaway machine"; exit 1; }

user "curl -fsSL https://raw.githubusercontent.com/guitaripod/tailscode-server/$FROM/install.sh | BRIDGE_RELEASE_BASE=https://github.com/guitaripod/tailscode-server/releases/download/$FROM BRIDGE_PASSWORD=$PASSWORD bash" >/dev/null 2>&1
eventually 60 "$answers"
check "a $FROM Mac: installed by its own installer, serving as $FORMER" \
  "$(runs "$FORMER") && $(serves "$FROM") && test -x ~/.claude-bridge/bin/claude-bridge && test ! -e ~/.tailscode-server"
check "a $FROM Mac: its program is signed under the former name" \
  "codesign -dv ~/.claude-bridge/bin/claude-bridge 2>&1 | grep -q 'Identifier=$FORMER'"

user 'echo kept > ~/.claude-bridge/keepsake.txt; echo "export BRIDGE_APNS_KEY=$HOME/.claude-bridge/AuthKey_TEST.p8" >> ~/.claude-bridge/config.env'
user '/usr/libexec/PlistBuddy -c "Add :EnvironmentVariables dict" -c "Add :EnvironmentVariables:MY_OWN string claude-bridge-tools" ~/Library/LaunchAgents/com.guitaripod.claude-bridge.plist'
if [ -n "$TAKES_BACK" ]; then
  user 'sed -i "" "2i\\
case \"\$0\" in */.tailscode-server/*) exit 1 ;; esac
" ~/.claude-bridge/run.sh'
fi

user 'rm -rf ~/release && mkdir -p ~/release'
scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$DIST"/*darwin-arm64* "$DIST/CHANGELOG-$VERSION.md" "$HOST:release/"
user "printf '%s\n' '$VERSION' > ~/release/latest.txt; nohup python3 -m http.server 8099 --bind 127.0.0.1 --directory ~/release >/dev/null 2>&1 &"
eventually 120 "curl -fsS --max-time 3 http://127.0.0.1:8099/latest.txt" || { echo "the release this test serves on that Mac never answered"; exit 1; }
user 'sed -i "" "s|\"base\":\"[^\"]*\"|\"base\":\"http://127.0.0.1:8099\"|" ~/.claude-bridge/install.json && launchctl kickstart -k gui/$(id -u)/com.guitaripod.claude-bridge'
eventually 60 "$answers"
eventually 60 "curl -fsS --max-time 10 -u claude:$PASSWORD 'http://127.0.0.1:$PORT/update?check=now' | grep -q '\"latestVersion\":\"$VERSION\"'"
check "a $FROM Mac: sees $VERSION where it was installed from" \
  "curl -fsS -u claude:$PASSWORD 'http://127.0.0.1:$PORT/update' | grep -q '\"updateAvailable\":true'"

user "curl -fsS -X POST -u claude:$PASSWORD http://127.0.0.1:$PORT/update" >/dev/null 2>&1

if [ -z "$TAKES_BACK" ]; then
  eventually 240 "$(runs "$OWN") && ! $(loaded "$FORMER") && test ! -e ~/.tailscode-server/move.json && $answers" ||
    flunk "the move did not finish in four minutes"
  check "moved: the server answers as $OWN on $VERSION, with the password it had" "$(runs "$OWN") && $(serves "$VERSION")"
  check "moved: the former agent is gone and nothing is left to start it" \
    "! $(loaded "$FORMER") && test ! -e ~/Library/LaunchAgents/$FORMER.plist"
  check "moved: the folder is the server's own and the former path is a link to it" \
    'test -L ~/.claude-bridge && test "$(readlink ~/.claude-bridge)" = "$HOME/.tailscode-server" && test "$(cat ~/.claude-bridge/keepsake.txt)" = kept'
  check "moved: the program carries its own name, answers to it, and is signed under the new agent's name" \
    "test \"\$(~/.tailscode-server/bin/tailscode-server --version)\" = 'tailscode-server $VERSION' && test -L ~/.tailscode-server/bin/claude-bridge && ~/.claude-bridge/bin/claude-bridge pair --link-only --any-host | grep -q '^tailscode://connect' && codesign -dv ~/.tailscode-server/bin/tailscode-server 2>&1 | grep -q 'Identifier=$OWN' && codesign --verify ~/.tailscode-server/bin/tailscode-server"
  check "moved: the runner starts the program by its new name from the new folder, and is still the installer's own" \
    'grep -Fxq "exec \"$HOME/.tailscode-server/bin/tailscode-server\"" ~/.tailscode-server/run.sh && test "$(shasum -a 256 ~/.tailscode-server/run.sh | cut -d" " -f1)" = "$(cat ~/.tailscode-server/run.sh.sha)"'
  check "moved: the settings name the new folder" \
    'grep -Fxq "export BRIDGE_APNS_KEY=$HOME/.tailscode-server/AuthKey_TEST.p8" ~/.tailscode-server/config.env'
  check "moved: the agent keeps what somebody added to it, under its new label and folder" \
    "/usr/libexec/PlistBuddy -c 'Print :Label' ~/Library/LaunchAgents/$OWN.plist | grep -Fxq '$OWN' && /usr/libexec/PlistBuddy -c 'Print :EnvironmentVariables:MY_OWN' ~/Library/LaunchAgents/$OWN.plist | grep -Fxq claude-bridge-tools && /usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' ~/Library/LaunchAgents/$OWN.plist | grep -Fxq \"\$HOME/.tailscode-server/run.sh\" && /usr/libexec/PlistBuddy -c 'Print :StandardOutPath' ~/Library/LaunchAgents/$OWN.plist | grep -Fxq \"\$HOME/.tailscode-server/bridge.log\""
  check "moved: nothing the install wrote still says the former name" \
    '! grep "claude-bridge" ~/.tailscode-server/run.sh ~/.tailscode-server/config.env ~/.tailscode-server/install.json'
  check "moved: the update it was is told as finished, not as failed" \
    "curl -fsS -u claude:$PASSWORD 'http://127.0.0.1:$PORT/update?check=false' | grep -Eq '\"phase\":\"(idle|succeeded)\"' && curl -fsS -u claude:$PASSWORD 'http://127.0.0.1:$PORT/update?check=false' | grep -q '\"manager\":\"launchd\"'"
  check "moved: the move left no job of its own behind" \
    "! $(loaded "$OWN.rename") && test ! -e ~/.tailscode-server/move.plist"

  user "sed -i '' 's|\"base\":\"[^\"]*\"|\"base\":\"http://127.0.0.1:8099\"|' ~/.tailscode-server/install.json"
  user "BRIDGE_STATE_DIR=\$HOME/.tailscode-server BRIDGE_RELEASE_BASE=http://127.0.0.1:8099 bash ~/.tailscode-server/install.sh --update" >/dev/null 2>&1
  eventually 60 "$answers"
  check "moved: its kept installer updates it in place under its own name, signed as before" \
    "$(runs "$OWN") && $(serves "$VERSION") && test -L ~/.tailscode-server/bin/claude-bridge && grep -Fq 'downloading the latest tailscode-server' ~/.tailscode-server/update.log && ! $(loaded "$FORMER") && codesign -dv ~/.tailscode-server/bin/tailscode-server 2>&1 | grep -q 'Identifier=$OWN'"
else
  eventually 720 'grep -q "\"attempts\":3" ~/.claude-bridge/move.json && ! grep -q "\"pid\"" ~/.claude-bridge/move.json' ||
    flunk "the move did not give up in twelve minutes"
  eventually 180 "$(runs "$FORMER") && $answers"
  check "taken back: the server answers as $FORMER on $VERSION" "$(runs "$FORMER") && $(serves "$VERSION")"
  check "taken back: the folder, the program and the agent are where they were" \
    "test -d ~/.claude-bridge && test ! -L ~/.claude-bridge && test ! -e ~/.tailscode-server && test -x ~/.claude-bridge/bin/claude-bridge && test ! -e ~/.claude-bridge/bin/tailscode-server && /usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' ~/Library/LaunchAgents/$FORMER.plist | grep -Fxq \"\$HOME/.claude-bridge/run.sh\" && test \"\$(cat ~/.claude-bridge/keepsake.txt)\" = kept"
  check "taken back: the program is still signed under the former name" \
    "codesign -dv ~/.claude-bridge/bin/claude-bridge 2>&1 | grep -q 'Identifier=$FORMER'"
  check "taken back: the settings still name the former folder" \
    'grep -Fxq "export BRIDGE_APNS_KEY=$HOME/.claude-bridge/AuthKey_TEST.p8" ~/.claude-bridge/config.env'
  check "taken back: no agent under the new name is left" \
    "! $(loaded "$OWN") && test ! -e ~/Library/LaunchAgents/$OWN.plist && ! $(loaded "$OWN.rename")"
  check "taken back: the reason is written down" \
    'grep -q "\"reason\":\"the server did not come up under com.guitaripod.tailscode-server\"" ~/.claude-bridge/move.json'
  user 'launchctl kickstart -k gui/$(id -u)/com.guitaripod.claude-bridge'
  eventually 30 "$answers"
  sleep 10
  check "taken back: a restart after three tries serves at once and tries no fourth" \
    "$answers && grep -q '\"attempts\":3' ~/.claude-bridge/move.json && test ! -e ~/.tailscode-server"
fi

[ "$FAILED" -eq 0 ] || {
  printf '\n--- what the Mac said ---\n'
  user 'tail -40 ~/.claude-bridge/bridge.log; cat ~/.claude-bridge/move.log ~/.claude-bridge/move.json 2>/dev/null; ls -la ~ ~/Library/LaunchAgents ~/.claude-bridge/bin 2>/dev/null; launchctl list | grep guitaripod' 2>&1 | tail -90
}
printf '\n%s passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]

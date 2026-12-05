# tailscode-server

The server [Tailscode](https://github.com/guitaripod/Tailscode) connects to, one per computer. It
runs the coding agents already on the machine ([Claude Code](https://docs.anthropic.com/en/docs/claude-code),
[opencode](https://opencode.ai), [Oh My Pi](https://github.com/can1357/oh-my-pi), Hermes, Codex,
Gemini CLI and any other [ACP](https://agentclientprotocol.com) agent) and serves them as HTTP
sessions with live streams, on one port, behind one door. Each agent uses its own sign-in (for
Claude Code, your subscription through the logged-in CLI), never an API key of this server's.

```sh
curl -fsSL https://raw.githubusercontent.com/guitaripod/tailscode-server/master/install.sh | bash
```

Until 1.52.0 it was called claude-bridge. A machine installed under that name moves itself the
first time it starts after updating: `~/.claude-bridge` becomes `~/.tailscode-server` (the old
path stays as a link), and the settings, the password, the address and every chat stay as they
are. The settings keep their `BRIDGE_` names, and "the bridge" in these pages is this server.

## What it does

- **Every chat on the machine, one list.** Chats started here, Claude Code chats from a terminal,
  and the chats opencode and Oh My Pi hold themselves, each with its model, and each continued
  from any client where it left off.
- **Live turns.** Token-by-token text, reasoning, tool calls, subagents with their own
  transcripts, compactions as a seam, the pictures an agent looked at.
- **One turn at a time, one shared queue.** A phone and a desktop can drive one chat; messages
  sent meanwhile wait on the server, where every client can edit or cancel them.
- **Work that outlives the app.** Schedules the machine asks itself, a wait a backgrounded phone
  can hold, Live Activity and turn-end pushes with an APNs key, and a turn the machine cut off
  recovered as a state with a resume.
- **The machine, read.** What a chat and the month cost, plan quotas, the project's git tree and
  which chat made which commit, full-transcript search. Nothing in a repository is ever changed.
- **Looks after itself.** Signs an agent in from a phone, installs agents from the ACP registry,
  updates itself when nothing is running, and turns off the `opencode serve` or omp-bridge it
  replaced.

Every route and event is in [docs/protocol.md](docs/protocol.md); self-update, releases and the
installer's tests are in [docs/updates.md](docs/updates.md); each release is in
[CHANGELOG.md](CHANGELOG.md). [CodingAgentKit](https://github.com/guitaripod/CodingAgentKit) is
the Swift client for this protocol.

## Requirements

- Linux (x86_64 or aarch64, glibc 2.35 or newer) or macOS 15+ on Apple silicon, and `curl`. The
  installer downloads a prebuilt program; a Swift 6 toolchain and `git` are needed only where
  that program does not fit, or with `--from-source`.
- At least one agent installed and signed in for the user the server runs as: Claude Code,
  opencode or Oh My Pi. More can be added from the app.
- [Tailscale](https://tailscale.com) on the machine and on the devices that reach it.

## Install

The command above downloads the latest release into `~/.tailscode-server/bin`, checks its
SHA-256, generates a password and registers a service that survives a reboot (`systemctl --user`
on Linux, a launch agent on macOS). Before installing it says what it found on the machine
(Tailscale, each agent, whether Claude Code is signed in), and it ends with what is left to do
and a pairing link and QR code for Tailscode.

Settings live in `~/.tailscode-server/config.env`; edit it and restart the service. Running the
command again updates in place and never overwrites an existing `config.env`. `--from-source`
builds instead of downloading (also the fallback when no prebuilt program fits), `--no-service`
skips the service, and `BRIDGE_PASSWORD=… bash` installs with a password a client already chose.

Homebrew: `brew install guitaripod/tap/tailscode-server`.

## Updating

Tailscode shows an update on the server's card and installs it in one press; unattended updating
is a switch there too. The server restarts only once nothing is running on the machine, so an
update never takes a turn with it. Running the install command again does the same by hand.

## Pairing a phone

```sh
tailscode-server pair                 # the link, a QR code, how to show it again
tailscode-server pair --link-only     # just the link, for scripts
tailscode-server pair --json          # everything, machine-readable
```

prints the `tailscode://connect?v=1&host=…&port=…&agent=claude&name=…[&key=…]` link the Tailscode
apps open, and a QR code of it for the phone's camera (colours on a terminal, plain blocks in a
pipe; `--color always|never` decides). It reads the port and password from the environment, then
from `config.env` in the state directory, so it works from a shell as well as from the installer.

- **Host**: this computer's MagicDNS name from `tailscale status --json`, else its tailnet IPv4,
  else IPv6. On a machine that is not on a tailnet (no Tailscale, signed out, turned off, not
  answering) it is the hostname with a plain note saying so, and no code, because a phone away
  from this network cannot use it; `--any-host` prints the code anyway, and `--link-only` refuses
  (exit 3) without it.
- **`key`** (the password) goes in the link only when the machine does not vouch for its tailnet:
  `BRIDGE_TAILNET_AUTH=off`, or no tailscale CLI, or tailscaled not answering, with a password set
  — the same three conditions under which the bridge's own door admits nobody without it. A
  machine whose tailnet gate is up gets a link without a password. The key is shown only on the
  terminal that asked, `PairingLink` redacts it everywhere it is printed by that type, and
  `--json` carries `redacted` beside `link`.
- **name** is the hostname, without its domain.

The installer ends by running exactly this.


## Running it by hand

```sh
git clone https://github.com/guitaripod/tailscode-server
cd tailscode-server
swift build -c release
BRIDGE_PASSWORD=change-me .build/release/tailscode-server

curl -u claude:change-me http://127.0.0.1:4098/status
```

As a service without the installer: [examples/tailscode-server.service](examples/tailscode-server.service)
is a systemd user unit (`systemctl --user enable --now tailscode-server`, then
`loginctl enable-linger "$USER"` so it runs without a login session); on macOS use a launch agent
with the same environment.

## Configuration

Everything is environment variables. Empty values fall back to the default.

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_PORT` | `4098` | Listen port |
| `BRIDGE_BIND` | `127.0.0.1` | Bind address. Set `BRIDGE_BIND=0.0.0.0` only when the machine sits behind Tailscale (or an equivalent private overlay) so tailnet clients can reach it |
| `BRIDGE_PASSWORD` | empty | HTTP Basic auth password (username `claude`). One of two keys: a request carrying it is admitted whoever sent it. Required only when the tailnet gate is off or tailscaled is not running — see Security |
| `BRIDGE_TAILNET_AUTH` | `same-user` | Who on the tailnet gets in without a password. `same-user` admits every node signed into the Tailscale account this machine is signed into; a comma-separated list of login names and `tag:` names admits exactly those; `off` disables the gate. Needs the `tailscale` CLI (found automatically; `BRIDGE_TAILSCALE` overrides the path) |
| `BRIDGE_PERMISSION` | `bypassPermissions` | Claude `--permission-mode`. `bypassPermissions` also passes `--dangerously-skip-permissions` |
| `BRIDGE_CLIENT_NOTE` | `1` | `0` stops appending the short note that tells Claude its replies are read in Tailscode (`--append-system-prompt`, text in `ClientNote.swift`). A conversation keeps the system prompt of its first request until it is compacted, so the switch reaches new chats |
| `BRIDGE_WORKDIR` | `~/agentapi-workdir` | Working directory for sessions that didn't choose one (created if missing, also passed as `--add-dir`); a session created with `directory` runs in its own |
| `BRIDGE_CLAUDE` | `~/.local/bin/claude` | Path to the `claude` binary |
| `BRIDGE_MODEL` | machine's | Default model for new sessions. Unset, it follows `~/.claude/settings.json` (`model`), falling back to `sonnet` |
| `BRIDGE_EFFORT` | machine's | Default reasoning effort. Unset, it follows `~/.claude/settings.json` (`effortLevel`), falling back to `medium` |
| `BRIDGE_AUTO_RESUME` | `0` | Resume interrupted turns automatically, machine-wide |
| `BRIDGE_PROCESS_TTL` | `1800` | Seconds an idle conversation's process is kept with nothing running |
| `BRIDGE_PROCESS_POOL` | `4` | Idle processes kept at once; past this the least recently used goes |
| `BRIDGE_LAUNCH_TIMEOUT` | `300` | Seconds a process that has never written a line gets before its launch is called failed |
| `BRIDGE_TURN_SILENCE_TTL` | `7200` | Seconds an open turn may go without a line from its process before it is ended |
| `BRIDGE_STALL_WINDOW` | `600` | Seconds a background shell past its budget must show no CPU and no output before it is ended; `0` leaves it to the person |
| `BRIDGE_STORE` | `~/.tailscode-server/sessions.json` | Session persistence. From 1.19 this file is an index of every conversation without its messages; each conversation's messages live in `conversations/<id>.json` beside it |
| `BRIDGE_PROJECTS` | `~/.claude/projects` | Claude Code CLI transcript root scanned for discoverable sessions |
| `BRIDGE_RELEASE_BASE` | the project's `releases/latest/download` | Installer only: where `latest.txt`, the archives and `CHANGELOG-<version>.md` are served from. A prebuilt install records the one it used in `install.json` and the bridge reads it from there |
| `BRIDGE_SRC` | `~/.tailscode-server/src` | The checkout self-update operates on (set by the installer's generated runner) |
| `BRIDGE_STATE_DIR` | `~/.tailscode-server` | Where the running binary's build stamp (`build.json`) is read from; update state always lives in `BRIDGE_STORE`'s directory |
| `BRIDGE_APNS_KEY` | empty | Path to an APNs `.p8` auth key. Set all four `BRIDGE_APNS_*` values to enable Live Activity and turn-end pushes; leave them empty and the bridge simply never pushes |
| `BRIDGE_APNS_KEY_ID` | empty | Key id of that `.p8` |
| `BRIDGE_APNS_TEAM_ID` | empty | Apple developer team id |
| `BRIDGE_APNS_TOPIC` | `com.guitaripod.tailscode.push-type.liveactivity` | Live Activity push topic; set it to your own bundle id + `.push-type.liveactivity` if you ship a different client |


## Security

Read this before deploying.

**What `bypassPermissions` means.** By default the bridge runs Claude with
`--permission-mode bypassPermissions --dangerously-skip-permissions`. Claude executes any tool
call — shell commands, file reads and writes, network access — without asking. Anyone who can
send a message to this server can run arbitrary commands as the user the bridge runs as. That
is the point of the tool (an unattended agent has nobody to answer permission prompts), but it
makes the HTTP surface equivalent to remote shell access.

**The tailnet is a credential.** Tailscale already authenticated every node with a device key
and an account, so the bridge asks tailscaled who is on the other end of each connection
(`tailscale whois`) and admits a node signed into the same Tailscale account as this machine
without a password (`BRIDGE_TAILNET_AUTH=same-user`, the default). A LAN neighbour, a Docker
bridge, a local browser tab, a shared node, a guest and a tagged server are not that account and
are refused. The password stays a second key for anything that is not on the tailnet, and a
client is told which door let it in (`/status` → `access`) or, on refusal, that only the tailnet
would (`401` with `{"error":"tailnet-only"}`), so it never asks for a password that does not
exist. Every other node on the tailnet is somebody's device: list them by login or tag to admit
them, or leave the default and hand them the password.

**Fail-closed startup.** The server refuses to start when nothing guards the door:
`BRIDGE_PASSWORD` empty, tailscaled not answering (or the gate `off`), and `BRIDGE_PERMISSION`
still `bypassPermissions`. Either set a password, run on a tailnet, or set
`BRIDGE_PERMISSION=default`.

**Deploy behind Tailscale only.** The default bind is `127.0.0.1`, which is only useful for
local experiments. The intended deployment is a machine on a
[Tailscale](https://tailscale.com) tailnet with `BRIDGE_BIND=0.0.0.0`, so that reachability is
gated by tailnet membership (WireGuard) and Basic auth is the second layer, not the only one.

**Never expose this server to the public internet.** Do not port-forward it, do not put it
behind a public reverse proxy, do not run it on a cloud box with an open firewall. Basic auth
over plain HTTP is not a sufficient boundary for something that executes shell commands.


## License

GPL-3.0. Copyright (c) 2026 Midgar Oy. See [LICENSE](LICENSE).

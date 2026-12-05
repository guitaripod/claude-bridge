# Updates and releases

How a server keeps itself current, and how a release is built and tested. "The bridge" is this server.

## Updating itself

A bridge can also be updated from your phone: `GET /update` reports the state, `POST /update` fetches, rebuilds
and restarts, reporting progress through a state file that outlives the restart.
[Tailscode](https://github.com/guitaripod/Tailscode) exposes this as a button on the server
screen, so the machine never needs an ssh session to keep current. An update refuses to run on a
checkout with uncommitted changes, and names the files rather than only saying so.

**A prebuilt install updates itself too, without a checkout.** The installer leaves two things in
the state directory: `install.json` (`{"mode":"release","repo":…,"base":…}`, where releases are
published) and `install.sh` with its `install.sh.sha256`, the installer that arrived inside the
release archive and was verified by the archive's own checksum. The bridge then answers `GET
/update` in exactly the shape a checkout gives:

- *What is newer* is the release's `latest.txt`, read with one conditional request (`ETag`) at
  most every five minutes however often a client asks (Check now has a ten-second floor), and
  compared as numbers (`1.10.0` is newer than `1.9.0`). A pointer that is not a plain dotted
  version is reported in `remote.error` and never acted on; with no network the answer keeps what
  was last heard, `remote.ok` is `false`, and the error says it could not reach the project.
- *What is new* is the `CHANGELOG-<version>.md` asset of that release (the changelog as of it,
  fetched once per version), cut down to the releases newer than the one running: `release.version`
  is the offered version, `release.commitsPastTag` is `0`, `release.notes` carries the sections.
  A release that publishes no such asset costs only the notes.
- *Doing it* is `POST /update` running the kept installer as `install.sh --update --managed`
  after checking it against its checksum again; it downloads the archive, refuses it unless its
  SHA-256 matches and the program starts, and only then puts it in place. A checksum that does not
  match leaves the running program, the installer and the record as they were, fails the job in
  its `download` step with the sentence the installer wrote, and counts against the unattended
  backoff like a build that does not compile. The quiet barrier, the phases, the job and the
  unattended policy are the checkout path's, untouched.

Only `behind` (the number of commits) is absent: a release machine does not count in commits. A
checkout wins over a record, and a machine installed by an older installer, without `install.json`
or a kept installer, says what is missing (`obstacle.kind` `noInstaller`) and is brought across by
running the install command once. `install.sh --update` on such a machine does the same download
and install by hand, finding the release where `install.json` says.

**The restart never takes a turn with it.** Stopping this process is how the new binary gets
loaded, and on Linux the supervisor tears down the whole control group — every `claude` the bridge
started dies with it. A check taken when the build *starts* says nothing about the machine four
minutes later when it ends, so the quiet test is a barrier at the exit: the bridge waits until
nothing is running on that machine (a turn it is running, a transcript somebody is growing in a
terminal, a sign-in halfway through its handshake), flushes, and only then exits. The wait is
reported as phase `waiting` rather than as silence, and it is given up rather than held forever.

**It can keep itself current.** `POST /update/auto {"enabled":true}` turns unattended updating on —
off by default, and the setting lives on the machine rather than on whichever device asked, so
every client reads back the same answer. It takes an update only when it can finish the job end to
end: a real supervisor, a clean checkout, a fetch that actually succeeded, and the same quiet
barrier. A commit that fails to build is not tried again until a newer one exists or an exponential
backoff runs out, and `automation.holdingOff` says which in words.

**A build that landed and was never started is one press.** `POST /update/restart` loads a binary
already on disk — no fetch, no rebuild — behind the same barrier. It refuses (`409`) on a machine
with no supervisor, because a bridge that exits with nothing to bring it back is a machine no
client can reach.

`UpdateStatus` is deliberately hard to misread: it reports the checkout's `version` *and* the
stamp of the binary actually **running** (`running`, `builtAt` — the installer writes a
`build.json` after every build), because those part company between a build and a restart —
`restartRequired` says so explicitly. The `remote` block records whether the remote was actually
reached and when, so a fetch that failed can never read as "up to date".

## Releases and the installer

`scripts/package-release.sh` builds `swift build -c release --static-swift-stdlib` and packs
`tailscode-server-<version>-<os>-<arch>.tar.gz` with its `.sha256` into `dist/`; the version is the
newest numbered heading of `CHANGELOG.md`, which must equal `BridgeVersion.fallback` (a test checks
it) and what the binary prints for `--version`. `.github/workflows/release.yml` runs it on a pushed
`X.Y.Z` tag for linux-x86_64 and linux-aarch64 inside `swift:6.4.1-jammy` (glibc 2.35, so the
archive runs on Ubuntu 22.04 and newer, Debian 12, Fedora and the like; it needs the system's
`libcurl.so.4`, which any machine that can run the installer's `curl` has) and for darwin-arm64 on
the `xcode-27` runner, then publishes them with `latest.txt`, the pointer the installer reads. Every
release is started on the machine that built it and sent a body after its headers before it is
published, because Xcode 26's Swift 6.3 miscompiles that wait (swiftlang/swift#84793) while Swift
6.4 does not.

Each archive also holds `install.sh`, and `CHANGELOG-<version>.md` (the changelog as of that
release, from its own heading down) is published beside it for the bridge to read.
`scripts/package-release.sh --notes-only` writes just that file once for all platforms.

`scripts/test-install.sh` exercises the installer offline against a fake release, with a `PATH`
that holds no `swift` and no `git`. `scripts/fake-release-server.py` is the release server the Swift
tests use (ETag, request log); the tests install from it into temporary homes and run whole
updates against it.

The move of an install from its former name is also run for real, from the 1.51.0 release to a
`dist/` packed here, on a service manager that is not a stand-in: `scripts/test-rename.sh` on
systemd in a rootless podman container, and `scripts/test-rename-mac.sh user@host` on launchd on
a throwaway Mac reached over ssh. `--takes-it-back` gives either a server that cannot start under
the new name and checks that the machine ends where it began. The container never gets anything
of the machine it runs on: `scripts/host-guard.sh` refuses root, docker and every line that hands
a container the host's devices, and fails a run that did not leave the desktop session as it found
it (`scripts/test-host-guard.sh` proves the guard with no container at all).

The bridge depends on CodingAgentKit's `PairingKit` product for the link format and the QR
encoder. `Package.swift` takes a sibling working copy (`../CodingAgentKit`) when there is one and
the published tag (`Kit.version`) otherwise; `TAILSCODE_SERVER_KIT_REMOTE=1` forces the tag, which a
release build should set.


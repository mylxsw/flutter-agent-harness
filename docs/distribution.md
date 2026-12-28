# Install and release Harness

Standalone downloads include the Dart runtime. The release page has builds for
Apple Silicon and Intel Macs, Linux x64 and arm64, and Windows x64.

On macOS or Linux, install the latest stable release into `~/.local/bin`:

```sh
curl -fsSL https://github.com/mylxsw/flutter-agent-harness/releases/latest/download/install.sh | sh
```

On Windows x64, install into `%LOCALAPPDATA%\Programs\harness` from PowerShell:

```powershell
irm https://github.com/mylxsw/flutter-agent-harness/releases/latest/download/install.ps1 | iex
```

Add the install directory to your PATH, then run `harness --version` and
`harness init`. Both installers honor `HARNESS_INSTALL_DIR`, check the archive
against the release's `SHA256SUMS`, and run the binary before replacing the
previous installation. To pin a release, download the installer from its
tagged release and run `sh install.sh v0.5.0` or
`& .\install.ps1 -Version v0.5.0`.

For a manual installation, download the archive and `SHA256SUMS` from the same
[GitHub release](https://github.com/mylxsw/flutter-agent-harness/releases).
Compare the archive's hash using `shasum -a 256 <archive>`,
`sha256sum <archive>`, or `Get-FileHash <archive> -Algorithm SHA256` before
extracting `harness` or `harness.exe`. Install Git and ripgrep separately if
needed. Linux users can install `bubblewrap` and run `harness doctor` to check
whether the host allows the sandbox to start.

## Shared sessions and the local daemon

Interactive Harness and `harness exec` start the daemon on demand. A daemon
serves one session store and owns its active turns and pending approvals. To
watch a turn from another terminal in the same workspace, use
`harness --session ID`. Use `/sessions` to find the ID. Both terminals can
submit a decision. The first valid decision takes effect. Closing a terminal
leaves the turn available to other clients. Ctrl+C cancels the active turn.

The daemon retains the 16 most recently used detached idle sessions. Attached
sessions, active turns, and running jobs stay loaded. Evicted sessions reopen
from their journals. Independently of session eviction, the coordinator
retains the 1,024 most recent completed approval receipts in the current
daemon. Within that window, repeating the same decision returns `duplicate`
and submitting a different decision returns `conflict`. Older IDs return
`invalid` and cannot run the tool again.

`harness daemon status` reports the daemon for the selected store.
`harness daemon stop` stops it, including any active turns.
The daemon started by the CLI exits after 30 seconds without clients or work.
Background jobs, external task watches, and schedules with a future run keep
it alive. Set `HARNESS_DAEMON_IDLE_SECONDS` to a positive number of seconds
before the CLI starts the daemon to change the delay.
`harness daemon serve` runs it in the foreground. A global Dart installation
also provides the `harnessd` command for foreground use. Foreground daemons
stay up until explicitly stopped. Pass the same
`--store DIR` to a client or daemon command to choose a specific store.
Clients starting the same store share one launch. A cold launch has up to two
minutes to become ready, including Dart compilation in source mode. If the
launcher exits early, the CLI reports that failure and points to foreground
`harness daemon serve` for diagnostics.

The daemon inherits the environment of the process that starts it. Restart
it after changing provider keys or tool environment variables that it reads
from the environment.

macOS and Linux clients use a Unix socket with mode `0600`. Windows clients
use IPv4 loopback. The store contains `daemon.pid`, endpoint metadata in
`daemon.json` and a separate private token. Requests are authenticated with
HMAC. The daemon uses JSON-RPC 2.0 over `/rpc` and streams live events via
`/events`. The session journal holds durable history. A live stream also
replays recent events and any pending prompt when a client attaches. See the
[harnessd RPC v1 contract](harnessd-rpc-v1.md).

Use `harness --standalone` for an interactive session owned by one CLI, or
`harness exec --local` for direct non-interactive execution. Dart hosts can
import `package:flutter_agent_harness/engine.dart` and pass a model, tools,
and an event log to `HarnessEngine`. Embedded hosts can answer locally or
submit decisions through the engine's approval coordinator.

## Homebrew tap

Each release publishes a ready-to-commit `harness.rb`. Copy the formula into
`Formula/harness.rb` in the tap repository and commit it there. The formula
selects the correct macOS or Linux archive and embeds its SHA-256. Smoke-test
the tap with `brew install OWNER/TAP/harness` and
`brew test OWNER/TAP/harness`. Use the stable release's formula for the
stable tap.

## Reproduce a binary and verify the release

Use Dart 3.14.2 on the target OS and architecture. From the repository root:

```sh
dart pub get --enforce-lockfile
(cd packages/harness_cli && dart pub get --enforce-lockfile)
out=$(mktemp -d)
dart compile exe -DHARNESS_VERSION=0.5.0-rc.1 packages/harness_cli/bin/harness.dart -o "$out/harness"
"$out/harness" --version
"$out/harness" doctor --json
```

The release build uses the tag version in `--version`. To compile, smoke-test
and package the macOS arm64 archive in one step, run:

```sh
python3 tool/release_assets.py build --tag v0.5.0 --target macos-arm64 --output "$out"
```

With all five target archives in the same directory, generate and verify the
installers, checksums and tap formula:

```sh
python3 tool/release_assets.py prepare --tag v0.5.0 --output "$out"
python3 tool/release_assets.py verify --tag v0.5.0 --output "$out"
(cd "$out" && shasum -a 256 -c SHA256SUMS)
ruby -c "$out/harness.rb"
```

The `Standalone release` workflow runs on `v*` tag pushes. It compiles and
runs each binary on its target architecture before publishing the five
archives and metadata together. A suffix such as `-rc.1` marks a prerelease.
The publish step can retry against a draft release if an upload was
interrupted.

## v0.5.0 merge and tag gate

1. Obtain an independent full-diff review and an independent Mac binary
   reproduction on the PR head SHA.
2. Routine PR checks cover formatting, static analysis, CLI tests and the
   non-isolation core suites on Ubuntu. For a release, manually run
   `Dart milestone` on the PR branch and confirm that all five full checks
   passed on that same head SHA (`verify` on Linux, macOS and Windows,
   `graph-arm64`, and `isolation`).
3. After merging, verify all five on the resulting `main` SHA. Coordinate the
   v0.5.0 tag and Phase 2A only after confirming that SHA.

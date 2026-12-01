# ColimaDock

A macOS menu bar app for Docker containers running in [Colima](https://github.com/abiosoft/colima), on this Mac or on other Macs over SSH. It's a [beerbellypig](https://beerbellypig.com/colimadock) app.

- **Using ColimaDock?** Read the [user guide](docs/guide.md). Downloads, release notes and issues live at [beerbellypig/colimadock](https://github.com/beerbellypig/colimadock).
- **Working on it?** Read on. This repository holds the source.

## How it works

ColimaDock is a plain AppKit app (`LSUIElement`, no Dock icon) built with SwiftPM. It has no daemon or helper. It runs the same command-line tools you would, and it reads their JSON output.

**This Mac.** Each Colima profile gets a `ColimaRuntime` that polls `colima ls --json` and that profile's Docker socket, every 5 seconds for `default` and every 15 for the others. `limactl` finds Lima disks still locked by a VM that's no longer running, and `ProcessTable` finds Lima and Colima processes left behind when their pid files are gone. The menu offers to clear both. Processes are identified by pid *and* start time, so a recycled pid is never signalled.

**Remote Macs.** `RemoteColima` runs `colima` and `docker` on the remote host through `/usr/bin/ssh` with `BatchMode=yes` and `StrictHostKeyChecking=yes`. That means no prompts, no unknown host keys, and no proxy jumps. Interactive logins belong in Terminal. A healthy remote is checked every 20 seconds. After a failure, the next checks come after 30, 60 and 120 seconds. Opening the menu re-checks any remote whose last check was more than 10 seconds ago.

**Port forwarding.** `RemoteTunnel` keeps one SSH control master per remote, under `/tmp/ColimaDock-*`. It adds and removes `-L` forwards bound to `127.0.0.1` as remote containers publish ports. At launch, ColimaDock stops masters left behind by an earlier instance that was killed or crashed.

**Docker commands.** `ColimaDock docker -- <args>` runs the Docker CLI against the preferred remote (`docker --host ssh://…`), or against the same profile on this Mac if the remote is down. Docker's SSH helper looks up `ssh` on `PATH`, so the app bundles a small shim in `Contents/Resources/DockerSSH/ssh` that keeps stdin open for `docker dial-stdio`.

**State.** Saved remotes (`remoteColimaHosts.v1`) and the Docker routing preference (`preferredDockerHost.v1`) are kept in `UserDefaults` under `com.beerbellypig.ColimaDock`. Open at Login uses `SMAppService.mainApp`, and its status always comes from macOS, never a stored copy.

## Layout

| Path | What's there |
| --- | --- |
| `Sources/ColimaDockApp.swift` | App delegate, the status item, the menu, Open at Login |
| `Sources/ColimaRuntime.swift` | Local Colima profiles: polling, VM and container actions, stale disk locks |
| `Sources/RemoteColima.swift` | Remote profiles over SSH: status, containers, stats, VM lifecycle |
| `Sources/RemoteTunnel.swift` | Per-remote SSH control master and port forwards; leftover cleanup |
| `Sources/DockerCommand.swift`, `DockerRouting.swift` | The `ColimaDock docker` launcher and target choice |
| `Sources/OrphanedProcesses.swift`, `ProcessTable.swift` | Untracked Lima/Colima processes, and stopping them safely |
| `Sources/AboutPanel.swift`, `RemoteConnectionForm.swift` | About panel; Add/Edit Remote Colima form |
| `Tests/` | XCTest suites; run in debug *and* release |
| `Scripts/` | Signing, install, release, icon drawing, the Docker SSH shim |
| `docs/guide.md` | The user guide |
| `docs/sparky.md` | Notes for one specific remote setup; not user documentation |

## Build and run

You need macOS 13 or later and the Swift toolchain from Xcode or the Command Line Tools. Run `make` on its own to list the targets.

| Command | What it does |
| --- | --- |
| `make run` | Test, build for this Mac, and launch, replacing a running ColimaDock |
| `make install` | Test, build, sign with Developer ID, replace `/Applications/ColimaDock.app`, and relaunch |
| `make test` | Debug and release test runs. A release-only miscompile once slipped past the debug tests |
| `make release VERSION=x.y.z` | Universal build, sign, notarize, tag, and publish a release on this repository |
| `make bless VERSION=x.y.z` | Copy that release and the user guide to `beerbellypig/colimadock` |

Use `make install` instead of `make run` to test anything that depends on where the app lives or how it's signed, such as Open at Login.

## Releases

Development happens on this repository's `master`. Versions are annotated tags (`vX.Y.Z`) on the master commit. Feature work merges with `--no-ff`, and the tag goes on the merge commit. Try changes with `make install`. Each published build gets a new version, so a fix after 1.0.0 is 1.0.1.

Shipping takes two steps:

1. `make release VERSION=x.y.z` builds a universal app, signs it with the Africa Code Academy Inc. Developer ID (team `99Q9DDS92L`), notarizes it, tags it, and publishes a GitHub release on this repository. It refuses to run without a clean, up-to-date `master`, a matching [changelog](CHANGELOG.md) entry, a single Developer ID identity (or `SIGN_IDENTITY`), the `aca-notary` notarytool keychain profile, and an authenticated `gh`.
2. `make bless VERSION=x.y.z` publishes that version to users. It downloads the release, checks its checksum, version, and notarization, and republishes it on [beerbellypig/colimadock](https://github.com/beerbellypig/colimadock) as the latest release. The repository's `README.md` becomes `docs/guide.md` as of that tag, and its `LICENSE` is that tag's MIT license with beerbellypig software as the copyright holder. It is safe to re-run.

## License

[MIT](LICENSE)

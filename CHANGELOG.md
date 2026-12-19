# Changelog

All notable changes to this project are documented in this file. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-19

### Changed

- Runners: ARC charts 0.15.1. `make arc` applies the new chart's CRDs before the controller, and `make runners` waits until the new controller has rolled out and each scale set on the old chart is gone before it installs it again; the README's "Upgrading ARC" section gives the order (#22)

## [0.1.9] - 2026-12-08

### Changed

- Runners: GitHub runner 2.338.2 in the runner image and for new Windows installs (#20)

## [0.1.8] - 2026-10-18

### Changed

- WSL: drop the VM's page cache on a timer, per-machine ceilings and swap path (#15)
- Runners: a Docker Hub pull-through cache for the runners' Docker daemons (#16)

## [0.1.7] - 2026-10-16

### Changed

- Runners: actions come from the image, not from codeload (#12)

## [0.1.6] - 2026-10-04

Internal changes only: 1 merged pull request.

## [0.1.5] - 2026-10-04

### Changed

- Runners: CI can push images to the cluster's registry (#8)

## [0.1.4] - 2026-10-03

### Changed

- Make arc / make runners skip releases a Flux HelmRelease owns (#6)

## [0.1.3] - 2026-10-03

### Changed

- Flux: runner values as ConfigMaps for HelmReleases (#4)

## [0.1.2] - 2026-10-03

### Changed

- install-runner: find the service through .service (Windows shortens long names) (#2)

## [0.1.1] - 2026-10-03

Internal changes only: 1 merged pull request.

## [0.1.0] - 2026-10-03

1 commit, without pull requests: [the history](https://github.com/cristiangirlea/self-hosted-ci/commits/v0.1.0).

[Unreleased]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.1.9...v0.2.0
[0.1.9]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.1.8...v0.1.9
[0.1.8]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.1.7...v0.1.8
[0.1.7]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.1.6...v0.1.7
[0.1.6]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.1.5...v0.1.6
[0.1.5]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.1.4...v0.1.5
[0.1.4]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/cristiangirlea/self-hosted-ci/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/cristiangirlea/self-hosted-ci/releases/tag/v0.1.0

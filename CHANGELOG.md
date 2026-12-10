# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.1] - 2026-12-10

### Changed

- `syspulse update` shows "Up to date" with a green check, and the notice of an installed update is green.
- In `syspulse help`, the commands, options and examples you type are in cyan; headings have no color.

## [1.0.0] - 2026-12-10

First release.

### Added

- Snapshot of CPU, memory, disk, network and GPU load, processor power, temperature and throttling,
  battery charge and health, and the busiest processes, with a one-line summary of what stands out.
- `--watch` refreshes the view until you press `q`, `Esc` or `Ctrl+C`.
- `--json` output, and `Get-SystemPulse` for PowerShell scripts.
- `syspulse config` for the default view, refresh interval, processes listed, sort and updates.
- Weekly background update with SHA-256 verification, and `syspulse update` to update now.

[1.0.1]: https://github.com/nebu0/syspulse/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/nebu0/syspulse/releases/tag/v1.0.0

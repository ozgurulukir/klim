# Changelog

All notable changes to this project will be documented in this file.

## [0.1.0] - 2026-12-14

### Added
- Headless CLI (`klim`) for managing jobs, reusable prompts, headless coding agents, run history, reports, and user-level scheduling.
- Multi-agent support (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) with read-only prompt execution and `--dry-run` / `--json` modes.
- Dynamic shell completion scripts for `bash`, `zsh`, `fish`, and PowerShell (`pwsh`).
- Cross-platform user data directory resolution (Linux XDG, macOS Application Support, Windows LocalAppData) with `KLIM_DATA_DIR` / `AUDIT_DATA_DIR` overrides.
- User-level multi-platform scheduler: `crontab` on Linux, `launchd` LaunchAgents on macOS, and Windows Task Scheduler (`schtasks.exe`) on Windows.
- Optional local Web UI dashboard (`klim ui`, bound to `127.0.0.1:4567`) with safe Markdown rendering, script/prompt libraries, live running indicator, and log viewer.

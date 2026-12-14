# Changelog

All notable changes to this project will be documented in this file.

## [0.1.1] - 2026-12-14

### Added
- `klim doctor [--json]` command to inspect OS/platform, Ruby version, writable user data directory, Git availability, native scheduler backend (`crontab`, `launchd`, `task_scheduler`), and installed headless agents.
- `KLIM_UI_HOST` and `KLIM_UI_PORT` environment variable support (alongside `AUDIT_UI_HOST` / `AUDIT_UI_PORT`) and `KLIM_DATA_DIR` propagation in Web UI background runner spawns.
- Additional default repo discovery roots for macOS (`~/Developer`) and Windows (`~/source/repos`) using `Platform.resolve_home`.

### Fixed
- First-run bootstrap (`Config#bootstrap!`) now seeds `sample-local-audit` with `source_type: "prompt"` and `repo_dir: Dir.pwd` instead of pointing to the read-only gem installation directory with an inline Bash script.
- `ScriptStore#check_syntax` now resolves `bash` via `PATH` and skips cleanly on systems without Bash (e.g., native Windows) instead of hardcoding `/bin/bash`.
- Fixed commit hash and message interpolation (`git_info.dig("commit", ...)`) in direct Ruby prompt runner and dry-run Markdown output.
- Added `doctor` and `schedule` subcommands to `bash`, `zsh`, `fish`, and `pwsh` shell completion scripts.

## [0.1.0] - 2026-12-14

### Added
- Headless CLI (`klim`) for managing jobs, reusable prompts, headless coding agents, run history, reports, and user-level scheduling.
- Multi-agent support (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) with read-only prompt execution and `--dry-run` / `--json` modes.
- Dynamic shell completion scripts for `bash`, `zsh`, `fish`, and PowerShell (`pwsh`).
- Cross-platform user data directory resolution (Linux XDG, macOS Application Support, Windows LocalAppData) with `KLIM_DATA_DIR` / `AUDIT_DATA_DIR` overrides.
- User-level multi-platform scheduler: `crontab` on Linux, `launchd` LaunchAgents on macOS, and Windows Task Scheduler (`schtasks.exe`) on Windows.
- Optional local Web UI dashboard (`klim ui`, bound to `127.0.0.1:4567`) with safe Markdown rendering, script/prompt libraries, live running indicator, and log viewer.

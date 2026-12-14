# Changelog

All notable changes to this project will be documented in this file.

## [0.3.0] - 2026-12-14

### Added
- **Reports Archive (`GET /reports`):** Browse, search, filter by job, download (`.md` via `?download=1`), and safely delete (`POST /reports/delete`) generated Markdown reports and matching `.err.log` files across all allowed report directories.
- **System Diagnostics & Agents (`GET /system`):** Web UI equivalent of `klim doctor` and `klim agents` showing Klim version, platform, Ruby version, writable user data directory, Git binary, user scheduler backend, and local headless coding-agent CLI availability with one-click `Create Job` shortcuts (`/jobs/new?agent_type=...`).
- **Duplicate / Clone Job (`GET /jobs/new?clone_from=<id>`):** Clone any existing job's repository, agent, prompt, schedule, and inline/file script settings into a new job form.
- **Dashboard `Dry-Run All` & Run History Pagination:** Added a `Dry-Run All` button next to `Run All Enabled` and URL-synchronized pagination (`page`, `per_page`: 25/50/100) for run history.

### Changed
- Upgraded `puma` requirement to `>= 7.2.1, < 9.0` (`puma 8.2.0`) and bumped GitHub Actions workflow actions.
- Clarified `prompt` vs. `inline` vs. `file` execution modes and custom script environment contract across English/Turkish docs and Agent Skills (`skills/klim/`).

### Fixed
- Localized remaining Web UI HTTP `403`/`404` and scheduler fallback error messages into `locales/en.yml` and `locales/tr.yml`.
- Fixed CSS custom property references (`--ink-muted` / `--ink`) on the topbar language switcher and updated Turkish README doc table links.

## [0.2.3] - 2026-12-14

### Security
- Upgraded `puma` from `6.6.1` to `7.2.4` (`~> 7.2, >= 7.2.1`) to resolve four high-severity Dependabot advisories related to PROXY Protocol v1 parsing.

### Added
- Added repository community health files (`CONTRIBUTING.md`, `SECURITY.md`, GitHub issue and PR templates).
- Added optimized Dependabot (`.github/dependabot.yml`) and CodeQL (`.github/workflows/codeql.yml`, `.github/codeql/codeql-config.yml`) configurations for Ruby and JavaScript.

## [0.2.2] - 2026-12-14

### Added
- Agent Skills (`skills.sh` / `agentskills.io` compliant) under `skills/klim/` and `skills/klim-scheduling/` installable via `npx skills add ozgurulukir/klim`, written in canonical English and platform-agnostic across Linux, macOS, and Windows.
- Packaged `skills/**/*` in `klim.gemspec` and documented `npx skills` installation in `README.md` and `README.tr.md`.

### Fixed
- Prevented protocol-relative open redirect (`//attacker.com`) in `GET /lang/:locale` when parsing `Referer`.
- Escaped inline `confirm(...)` dialog strings via `JSON.generate` (`js_str` helper) across Dashboard, Prompts, Scripts, Schedule, and Logs views so quotes in job/prompt titles cannot break JS syntax.
- Standardized fallback empty/error Markdown report headers in `Runner#format_report_body` to canonical English.

## [0.2.1] - 2026-12-14

### Removed
- Removed `.env.example` and the `dotenv` runtime dependency so running `klim` inside another repository never auto-loads that repository's `.env` file.

### Changed
- Updated configuration docs (`docs/config-reference.md` and `docs/config-reference.tr.md`) with Linux/macOS (`export`) and Windows PowerShell (`$env:`) environment variable examples.

## [0.2.0] - 2026-12-14

### Added
- Dependency-free i18n (`AuditManager::I18n` with `locales/en.yml` and `locales/tr.yml`) using English (`en`) as canonical default and Turkish (`tr`) as secondary locale.
- Web UI language switcher (`EN / TR`) in the topbar backed by `GET /lang/:locale`, `klim_lang` cookie, `?lang=` query parameter, `KLIM_LANG` env var, and `Accept-Language` fallback.
- Global CLI `--lang <en|tr>` flag and `KLIM_LANG` support while keeping all CLI commands, subcommands, and flags canonical English.
- Locale-aware first-run seed defaults for `Config#bootstrap!` and `PromptStore#bootstrap!` (English by default, Turkish when `tr` is selected).
- Bilingual documentation structure: canonical English `README.md` and `docs/*.md` paired with Turkish `README.tr.md` and `docs/*.tr.md` with cross-language links.

### Changed
- Localized all Web UI views, forms, tables, empty states, inline JavaScript status messages, page titles, and flash notices across Dashboard, Jobs, Prompts, Scripts, Schedule, Logs, and Reports.
- Removed stale single-agent (`AGY`-only) application branding references from docs, templates, CSS keyframes, and `bin/setup_cron.sh`.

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

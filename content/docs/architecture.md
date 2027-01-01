---
title: Architecture
description: Core components, execution modes, locking, process-group timeouts, and security boundaries.
category: Explanation
order: 3
lang: en
kind: doc
source_doc: docs/architecture.md
---
# Architecture

Klim is a single-user, local-first Ruby application split into a headless core (`lib/audit_manager/`) and an optional Sinatra + Puma Web UI (`bin/ui.rb`).

## Core components

- **`Platform` (`lib/audit_manager/platform.rb`).** Detects OS (`:linux`, `:macos`, `:windows`) and resolves the user data directory (`KLIM_DATA_DIR`, then OS defaults).
- **`I18n` (`lib/audit_manager/i18n.rb`, `locales/*.yml`).** Provides dependency-free localization with English (`en`) as canonical default and Turkish (`tr`) as secondary locale.
- **`Config` (`lib/audit_manager/config.rb`).** Defines data paths and runs idempotent first-run directory and empty-store bootstrap (`jobs.json`).
- **`JobStore`, `PromptStore`, and `ChainStore` (`lib/audit_manager/*_store.rb`).** Persist JSON data atomically (`tempfile` and `File.rename`) under store locks.
- **`AgentRegistry` (`lib/audit_manager/agent_registry.rb`).** Builds CLI commands and resolves binaries via `PATH`/`PATHEXT` for `agy`, `claude`, `codex`, `opencode`, `gemini`, and `custom`.
- **`Runner`, `WorktreeManager`, and `ChainRunner` (`lib/audit_manager/`).** Execute `prompt` jobs directly in Ruby and `inline`/`file` scripts via `Open3.popen3` argument arrays, enforce per-job/chain non-blocking `flock` and process-group timeouts, isolate `worktree_write` changes on `klim/<job>/<ts>` branches, and pass `klim-handoff` envelopes across chain steps.
- **`Scheduler` (`lib/audit_manager/scheduler.rb` facade + `lib/audit_manager/scheduler/` modules).** Composes `cron_parser.rb`, `unified_diff.rb`, and platform backends (`crontab_backend.rb`, `launchd_backend.rb`, `task_scheduler_backend.rb`) to manage user-level schedules in `crontab` (Linux), `~/Library/LaunchAgents` `launchd` plists (macOS), and `schtasks.exe` (Windows).
- **`CLI` and `Completions` (`lib/audit_manager/cli.rb`, `cli_commands.rb`, `cli_chain_commands.rb`, `completions.rb`).** Route headless commands with `--json` output and generate shell completions (`bash`, `zsh`, `fish`, `pwsh`).
- **Web UI (`DashboardApp` in `lib/audit_manager/web/dashboard_app.rb`, assembled by `AuditManager::Web::Server.build_app` via `config.ru`, launched by `bin/ui.rb`).** Serves an optional loopback-only (`127.0.0.1:4567`) web dashboard split into `lib/audit_manager/web/routes/*`, `lib/audit_manager/web/helpers/*`, and `lib/audit_manager/web/middleware/*`, with `MarkdownRenderer` HTML/URL sanitization and `File.realpath` report path guards. `public/js/*` and `public/css/*` (imported in cascade order by `public/style.css`) are loaded in order from `views/layout.erb` without a JS/CSS bundler.

## Execution modes (`source_type`): when to use a script

Most jobs do **not** need a script. Klim provides three explicit modes:

| Mode (`source_type`) | Stored script | When to use | Cross-platform |
|---|---|---|---|
| `prompt` *(default, recommended)* | None (`script_path: null`) | Standard agent tasks. Klim collects Git context and invokes the selected agent directly in Ruby. | Linux, macOS, Windows (no Bash required) |
| `inline` | `<data_dir>/scripts/inline/<job_id>.sh` (POSIX) / `.ps1` (Windows) | Job-specific pre/post processing, conditional checks, or custom wrapper logic unique to one job. | Extension from `Config.default_script_ext`: `.sh` on POSIX, `.ps1` on Windows |
| `file` | Any existing script path | Shared script reused across multiple jobs or maintained inside a repo/library (`.sh`, `.ps1`, `.bat`, `.cmd`). | Linux/macOS (`.sh`), Windows (`.ps1` via `pwsh`, `.bat`/`.cmd` via `cmd.exe`, `.sh` via `bash`) |

**Script contract (`inline` and `file`):**

- Klim sets the working directory to `repo_dir`.
- Klim passes job context via environment variables (`AUDIT_JOB_ID`, `AUDIT_REPO_DIR`, `AUDIT_AGENT_TYPE`, `AUDIT_AGENT_BIN`, `AUDIT_PROMPT`, and related fields; see [Configuration Reference](/docs/configuration/)).
- Klim saves `stdout` as the Markdown report, writes non-empty `stderr` to `.err.log`, and marks exit code `0` as `ok`.
- **Trusted wrappers.** Klim validates a job's `agent_args` in Ruby (`AgentRegistry.validate_agent_args!`) before invoking the script, so the shipped scripts (`bin/default_agent_runner.sh`, `bin/default_agent_runner.ps1`, `examples/sample_file_audit.sh`) do **not** re-enforce the forbidden/dangerous flag denylist. Run jobs through `klim run` / `bin/runner.rb` (which validate); never pass untrusted `AUDIT_AGENT_ARGS` to a shipped script directly. The scripts fail closed on `--`, and a dangerous flag both suppresses their isolation default and reaches the agent. Any **custom** `inline`/`file` script you write is likewise your own responsibility: it receives `AUDIT_AGENT_ARGS` verbatim and must validate it if the value is not trusted.

## Concurrency and timeout model

1. Before running a job, `Runner#run_job` acquires `File::LOCK_EX | File::LOCK_NB` on `<data_dir>/locks/jobs/<job_id>.lock`, verifying the locked inode is still the one at that path. If another run holds the lock, it appends a `skipped_locked` record to `history.jsonl` and exits cleanly.
2. `Runner` spawns child processes without shell interpolation (`Open3.popen3`) in their own process group (`pgroup: true` on POSIX, `new_pgroup: true` on Windows).
3. On timeout, POSIX sends `SIGTERM` then `SIGKILL` to `-pid`; Windows invokes `taskkill /T /F /PID <pid>`.

## Security boundaries

- Strictly user-level: never writes to `/etc`, `/var/log`, `/usr/local/bin`, or system schedulers.
- Web UI binds to `127.0.0.1` by default (no remote exposure).
- `GET /reports` enforces `File.realpath` containment within configured report directories and restricts extensions to `.md` and `.err.log`.
- `MarkdownRenderer` strips raw HTML and blocks unsafe URL schemes (`javascript:`, `data:`, etc.).

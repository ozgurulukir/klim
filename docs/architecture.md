# Architecture

English | [Türkçe](architecture.tr.md)

Klim is a single-user, local-first Ruby application split into a headless core (`lib/audit_manager/`) and an optional Sinatra + Puma Web UI (`bin/ui.rb`).

## Core Components

- **`Platform` (`lib/audit_manager/platform.rb`):** Detects OS (`:linux`, `:macos`, `:windows`) and resolves the user data directory (`KLIM_DATA_DIR` / `AUDIT_DATA_DIR` > XDG / Application Support / LocalAppData).
- **`I18n` (`lib/audit_manager/i18n.rb`, `locales/*.yml`):** Dependency-free localization with English (`en`) as canonical default and Turkish (`tr`) as secondary locale.
- **`Config` (`lib/audit_manager/config.rb`):** Single source of truth for data paths and idempotent first-run bootstrap (`sample-local-audit` in `prompt` mode).
- **`JobStore` & `PromptStore` (`lib/audit_manager/job_store.rb`, `prompt_store.rb`):** Atomic persistence (`tempfile` + `File.rename`) guarded by store locks.
- **`AgentRegistry` (`lib/audit_manager/agent_registry.rb`):** Canonical command builder and `PATH`/`PATHEXT` binary resolver for `agy`, `claude`, `codex`, `opencode`, `gemini`, and `custom`.
- **`Runner` (`lib/audit_manager/runner.rb`):** Executes `prompt` jobs directly in Ruby (cross-platform, no Bash required) and `inline`/`file` scripts via argument arrays (`Open3.popen3`), enforcing per-job non-blocking `flock` and process-group timeouts.
- **`Scheduler` (`lib/audit_manager/scheduler.rb`):** User-level scheduler abstraction targeting `crontab` (Linux), `~/Library/LaunchAgents` `launchd` plists (macOS), and `schtasks.exe` (Windows).
- **`CLI` & `Completions` (`lib/audit_manager/cli.rb`, `cli_commands.rb`, `completions.rb`):** Headless command router with `--json` output and dynamic shell completions (`bash`, `zsh`, `fish`, `pwsh`).
- **`DashboardApp` (`bin/ui.rb`):** Optional loopback-only (`127.0.0.1:4567`) web dashboard with `MarkdownRenderer` HTML/URL sanitization and `File.realpath` report path guards.

## Execution Modes (`source_type`): When to Use a Script

Most jobs do **not** need a script. Klim provides three explicit modes:

| Mode (`source_type`) | Stored script | When to use | Cross-platform |
|---|---|---|---|
| `prompt` *(default, recommended)* | None (`script_path: null`) | Standard agent tasks. Klim collects Git context and invokes the selected agent directly in Ruby. | Linux, macOS, Windows (no Bash required) |
| `inline` | `<data_dir>/scripts/<job_id>.sh` | Job-specific pre/post processing, conditional checks, or custom wrapper logic unique to one job. | POSIX natively; Windows via `bash` in `PATH` |
| `file` | Any existing script path | Shared script reused across multiple jobs or maintained inside a repo/library (`.sh`, `.ps1`, `.bat`, `.cmd`). | Linux/macOS (`.sh`), Windows (`.ps1` via `pwsh`, `.bat`/`.cmd` via `cmd.exe`, `.sh` via `bash`) |

**Script contract (`inline` and `file`):**
- Executed with working directory set to `repo_dir`.
- Receives job context via environment variables (`AUDIT_JOB_ID`, `AUDIT_REPO_DIR`, `AUDIT_AGENT_TYPE`, `AUDIT_AGENT_BIN`, `AUDIT_PROMPT`, and related fields; see [Configuration Reference](config-reference.md)).
- `stdout` is saved as the Markdown report; `stderr` is saved to `.err.log` when non-empty; exit code `0` marks the run `ok`.

## Concurrency & Timeout Model

1. Before running a job, `Runner#run_job` acquires `File::LOCK_EX | File::LOCK_NB` on `<data_dir>/locks/<job_id>.lock`. If another run holds the lock, it appends a `skipped_locked` record to `history.jsonl` and exits cleanly.
2. Child processes are spawned without shell interpolation (`Open3.popen3`) in their own process group (`pgroup: true` on POSIX, `new_pgroup: true` on Windows).
3. On timeout, POSIX sends `SIGTERM` then `SIGKILL` to `-pid`; Windows invokes `taskkill /T /F /PID <pid>`.

## Security Boundaries

- Strictly user-level: never writes to `/etc`, `/var/log`, `/usr/local/bin`, or system schedulers.
- Web UI binds to `127.0.0.1` by default (no remote exposure).
- `GET /reports` enforces `File.realpath` containment within configured report directories and restricts extensions to `.md` and `.err.log`.
- `MarkdownRenderer` strips raw HTML and blocks unsafe URL schemes (`javascript:`, `data:`, etc.).

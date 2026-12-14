# Klim

[![Gem Version](https://img.shields.io/gem/v/klim.svg)](https://rubygems.org/gems/klim)
[![Gem Downloads](https://img.shields.io/gem/dt/klim.svg)](https://rubygems.org/gems/klim)
[![CI](https://github.com/ozgurulukir/klim/actions/workflows/ci.yml/badge.svg)](https://github.com/ozgurulukir/klim/actions/workflows/ci.yml)
[![Ruby >= 3.1](https://img.shields.io/badge/Ruby-%3E%3D%203.1-CC342D.svg)](https://www.ruby-lang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![skills.sh](https://img.shields.io/badge/skills.sh-ozgurulukir%2Fklim-000000.svg)](https://skills.sh/ozgurulukir/klim)

English | [Türkçe](README.tr.md)

User-level, cross-platform Ruby CLI and optional local dashboard for scheduling and running headless coding-agent jobs (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) across local Git repositories. Never requires root privileges or touches system directories (`/etc`, `/var/log`, `/usr/local/bin`).

> [!NOTE]
> All runtime state (`jobs.json`, `prompts.json`, `chains.json`, `chains/`, `scripts/`, `reports/`, `locks/`, `logs/`, `history.jsonl`) is stored in your OS user data directory:
> - **Linux:** `$XDG_DATA_HOME/klim` (default: `~/.local/share/klim`)
> - **macOS:** `~/Library/Application Support/klim`
> - **Windows:** `%LOCALAPPDATA%\klim`
>
> Override anytime with `KLIM_DATA_DIR` (or legacy `AUDIT_DATA_DIR`).

## Quickstart

```bash
# Install from RubyGems
gem install klim
klim doctor
klim --help

# Or run from source
bundle install
bundle exec ruby test/audit_manager_test.rb
bundle exec exe/klim status
bundle exec exe/klim ui
```

The optional Web UI listens on `http://127.0.0.1:4567`. On first run, Klim seeds a read-only sample job (`sample-local-audit`) and 4 reusable prompts in your user data directory.

## Key Features

- **Headless CLI (`klim`):** Manage jobs, linear job chains, reusable prompts, headless agents, run history, reports, and schedules without opening a browser (`run`, `status`, `doctor`, `jobs`, `chains`, `prompts`, `agents`, `history`, `reports`, `schedule`, `ui`, `completion`, `--json`, `--dry-run`).
- **Linear Job Chains & `klim-handoff`:** Chain existing jobs sequentially (e.g., Audit → 2nd Opinion → Action Plan) across different agents with deterministic structured JSON handoff (` ```json klim-handoff `), isolated per-run artifact storage (`chains/<id>/runs/<run_id>/`), `best_effort` or `strict` validation, early stop (`continue: false`), and optional chain-level cron scheduling.
- **Dynamic shell completions:** `klim completion <bash|zsh|fish|pwsh>` with live completion of configured job IDs, saved prompt IDs, and agents.
- **Multi-agent headless execution & isolated worktree writes:** Supports `agy`, `claude`, `codex`, `opencode`, `gemini`, and `custom` CLIs. Default `source_type: "prompt"` runs directly in Ruby without requiring Bash; `inline` and `file` script modes remain supported. Jobs default to `workspace_mode: "read_only"` and optionally support `workspace_mode: "worktree_write"` (runs in an ephemeral `klim/<job>/<ts>` Git worktree branch, commits changes locally without ever pushing, appends a `Worktree Summary` diff stat to the report, and removes the temporary worktree directory).
- **User-level multi-platform scheduler:** Linux user `crontab`, macOS `~/Library/LaunchAgents` (`launchd`), and Windows Task Scheduler (`schtasks.exe`).
- **Optional local Web UI (`klim ui`):** Sinatra + Puma dashboard on `127.0.0.1:4567` with EN/TR localization (`KLIM_LANG=en|tr` or topbar switcher), AI Draft autofill across Jobs/Chains/Prompts/Scripts, Job Chains (`/chains`), Reports Archive (`/reports`) with follow-up links, System Diagnostics (`/system`), Prompt & Script libraries, live running indicator, filterable & paginated history, sanitized Markdown/raw/`stderr` report viewer, and log viewer.
- **Safety & concurrency:** Per-job non-blocking `flock` (`skipped_locked`), process-group timeout termination (`timeout`), shell-free `Open3` argument-array execution, atomic JSON writes, and `File.realpath` report path guards.

## Shell Completion

```bash
# Bash
eval "$(klim completion bash)"
# Zsh
eval "$(klim completion zsh)"
# Fish
klim completion fish | source
# PowerShell (pwsh)
klim completion pwsh | Out-String | Invoke-Expression
```

## Agent Skills (`skills.sh`)

Install Klim's [agentskills.io](https://agentskills.io) skills so coding agents (Claude Code, OpenCode, Codex, Cursor, Antigravity, etc.) can operate `klim` headlessly:

```bash
# Install into the current project
npx skills add ozgurulukir/klim

# Or install globally across projects
npx skills add ozgurulukir/klim -g

# Install a single skill
npx skills add ozgurulukir/klim --skill klim
```

Included skills:
- `klim` (`skills/klim/SKILL.md`): End-to-end headless CLI operations (`doctor`, `jobs`, `prompts`, `run`, `reports`, `history`, `--json`, `--dry-run`).
- `klim-scheduling` (`skills/klim-scheduling/SKILL.md`): User-level cross-platform scheduling (`crontab`, `launchd`, `schtasks`) and troubleshooting.

## Documentation

Documentation follows the Diátaxis framework (canonical English with Turkish `*.tr.md` translations):

| Type | English | Türkçe | Purpose |
|---|---|---|---|
| Tutorial | [docs/getting-started.md](docs/getting-started.md) | [docs/getting-started.tr.md](docs/getting-started.tr.md) | Step-by-step setup to your first job and report |
| Explanation | [docs/architecture.md](docs/architecture.md) | [docs/architecture.tr.md](docs/architecture.tr.md) | Components, locking, timeouts, and security boundaries |
| Reference | [docs/api-and-data-contracts.md](docs/api-and-data-contracts.md) | [docs/api-and-data-contracts.tr.md](docs/api-and-data-contracts.tr.md) | CLI commands, exit codes, HTTP endpoints, and JSON/JSONL schemas |
| Reference | [docs/config-reference.md](docs/config-reference.md) | [docs/config-reference.tr.md](docs/config-reference.tr.md) | Environment variables, OS data paths, and directory layout |
| How-to | [docs/runbook.md](docs/runbook.md) | [docs/runbook.tr.md](docs/runbook.tr.md) | Daily operations, OS scheduler setup, and troubleshooting |

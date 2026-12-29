# Klim - CLI manager for agents

[![Gem Version](https://img.shields.io/gem/v/klim.svg)](https://rubygems.org/gems/klim)
[![Gem Downloads](https://img.shields.io/gem/dt/klim.svg)](https://rubygems.org/gems/klim)
[![CI](https://github.com/ozgurulukir/klim/actions/workflows/ci.yml/badge.svg)](https://github.com/ozgurulukir/klim/actions/workflows/ci.yml)
[![Ruby >= 3.2](https://img.shields.io/badge/Ruby-%3E%3D%203.2-CC342D.svg)](https://www.ruby-lang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![skills.sh](https://img.shields.io/badge/skills.sh-ozgurulukir%2Fklim-000000.svg)](https://skills.sh/ozgurulukir/klim)

English | [Türkçe](README.tr.md)

User-level, cross-platform Ruby CLI and optional local dashboard for scheduling and running headless coding-agent jobs (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) across local Git repositories. Never requires root privileges or touches system directories (`/etc`, `/var/log`, `/usr/local/bin`).

> [!NOTE]
> All runtime state (`jobs.json`, `prompts.json`, `chains.json`, `chains/`, `worktrees/`, `worktree_meta/`, `scripts/`, `reports/`, `locks/`, `logs/`, `history.jsonl`) is stored in your OS user data directory:
>
> - **Linux:** `$XDG_DATA_HOME/klim` (default: `~/.local/share/klim`)
> - **macOS:** `~/Library/Application Support/klim`
> - **Windows:** `%LOCALAPPDATA%\klim`
>
> Override anytime with `KLIM_DATA_DIR`.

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

The optional Web UI listens on `http://127.0.0.1:4567`. On first run, `Config#bootstrap!` creates empty
`jobs.json` and `PromptStore#bootstrap!` creates empty `prompts.json` in your user data directory;
`chains.json` is created lazily on the first chain save. You author only the prompts, chains, and jobs you explicitly want.

> [!NOTE]
> No prompt library and no example chain/job JSON are shipped: `data/` is gitignored and excluded from the gem. Pattern guidance lives in prose docs and step lists; see [CONTRIBUTING.md](CONTRIBUTING.md#no-prompt-library-or-example-json-assets).

## Screenshots

![Klim Multi-Repo Job Dashboard](docs/screenshots/dashboard.png)

<details>
<summary>More screenshots (Chains, Report Archive, Markdown Report)</summary>

### Job chains

![Klim Job Chains](docs/screenshots/chains.png)

### Report archive

![Klim Report Archive](docs/screenshots/reports.png)

### Markdown report and worktree summary

![Klim Markdown Report](docs/screenshots/report-view.png)

</details>

## Key features

- **Headless CLI (`klim`).** Manage jobs, linear job chains, reusable prompts, headless agents, run history, reports, and schedules without a browser (`run`, `status`, `doctor`, `jobs`, `chains`, `prompts`, `agents`, `history`, `reports`, `schedule`, `cron`, `gc`, `ui`, `completion`, `version`, `--json`, `--dry-run`). Edit saved jobs, chains, and prompts in place with `jobs|chains|prompts update` (read-modify-write, `--dry-run`, `--json`).
- **Linear job chains and `klim-handoff`.** Chain existing jobs sequentially across the same or different agents (for example, an audit followed by a second opinion and an action plan). Each step writes structured JSON (```` ```json klim-handoff ````) to `chains/<id>/runs/<run_id>/`, supports `best_effort` or `strict` validation, stops early on `continue: false`, and accepts optional chain-level cron scheduling.
- **Dynamic shell completions.** Run `klim completion <bash|zsh|fish|pwsh>` for live completion of configured job IDs, saved prompt IDs, and agents.
- **Multi-agent execution and isolated worktree writes.** Supports `agy`, `claude`, `codex`, `opencode`, `gemini`, and `custom` CLIs. Default `source_type: "prompt"` runs directly in Ruby without Bash; `inline` and `file` script modes remain supported. Jobs default to `workspace_mode: "read_only"`. Setting `workspace_mode: "worktree_write"` runs the agent in an ephemeral `klim/<job>/<ts>` Git worktree branch, commits changes locally without pushing, appends a `Worktree Summary` diff stat to the report, and removes the temporary worktree directory; opt-in `worktree_autonomous` additionally instructs the agent (prompt-level, not Git-enforced) to push the isolated `klim/...` branch and manage PRs via `gh`/`glab`.
- **User-level multi-platform scheduler (`klim schedule` / `klim cron`).** Installs schedules in Linux user `crontab`, macOS `~/Library/LaunchAgents` (`launchd`), or Windows Task Scheduler (`schtasks.exe`).
- **Optional local Web UI (`klim ui`).** Sinatra + Puma dashboard on `127.0.0.1:4567` with EN/TR localization (`KLIM_LANG=en|tr` or topbar switcher). Includes AI Draft autofill for jobs, chains, prompts, and scripts, Job Chains (`/chains`), Reports Archive (`/reports`) with follow-up links, System Diagnostics (`/system`), prompt and script libraries, user-level scheduler management (`/cron`), a live running indicator, filterable paginated history, sanitized Markdown/raw/`stderr` report viewing, and a log viewer.
- **Safety and concurrency.** Enforces per-job non-blocking `flock` (`skipped_locked`), process-group timeout termination (`timeout`), shell-free `Open3` argument-array execution, atomic JSON writes, and `File.realpath` report path guards.

## Shell completion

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

## Agent skills (`skills.sh`)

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

- `klim` (`skills/klim/SKILL.md`): End-to-end headless CLI operations (`doctor`, `jobs`/`chains`/`prompts` create and in-place `update`, `chains`, `klim-handoff`, `worktree_write`, `run`, `reports`, `history`, `gc`, `--json`, `--dry-run`).
- `klim-scheduling` (`skills/klim-scheduling/SKILL.md`): User-level cross-platform scheduling for jobs and chains (`crontab`, `launchd`, `schtasks`) and troubleshooting.

## Documentation

Documentation follows the Diátaxis framework (canonical English with Turkish `*.tr.md` translations):

| Type | English | Türkçe | Purpose |
|---|---|---|---|
| Tutorial | [docs/getting-started.md](docs/getting-started.md) | [docs/getting-started.tr.md](docs/getting-started.tr.md) | Step-by-step setup to your first job and report |
| How-to | [docs/use-cases.md](docs/use-cases.md) | [docs/use-cases.tr.md](docs/use-cases.tr.md) | Practical workflows for nightly audits, chains, isolated worktree fixes, and Web UI drafting |
| How-to | [docs/chain-patterns.md](docs/chain-patterns.md) | [docs/chain-patterns.tr.md](docs/chain-patterns.tr.md) | Prose recipes for per-issue waves, repository sweeps, verification loops, and prompt placement |
| Explanation | [docs/architecture.md](docs/architecture.md) | [docs/architecture.tr.md](docs/architecture.tr.md) | Components, locking, timeouts, and security boundaries |
| Reference | [docs/api-and-data-contracts.md](docs/api-and-data-contracts.md) | [docs/api-and-data-contracts.tr.md](docs/api-and-data-contracts.tr.md) | CLI commands, exit codes, HTTP endpoints, and JSON/JSONL schemas |
| Reference | [docs/config-reference.md](docs/config-reference.md) | [docs/config-reference.tr.md](docs/config-reference.tr.md) | Environment variables, OS data paths, and directory layout |
| How-to | [docs/runbook.md](docs/runbook.md) | [docs/runbook.tr.md](docs/runbook.tr.md) | Daily operations, OS scheduler setup, and troubleshooting |

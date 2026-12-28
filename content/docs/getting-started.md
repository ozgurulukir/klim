---
title: Getting Started
description: Step-by-step setup from installation to your first headless job, report, and user-level schedule.
category: Start
order: 1
lang: en
kind: doc
source_doc: docs/getting-started.md
---
# Getting started

This guide covers installing Klim, verifying your environment, running your first headless job, reading reports, and enabling user-level scheduling.

> [!NOTE]
> All runtime state (`jobs.json`, `prompts.json`, `chains.json`, `worktrees/`, `scripts/`, `reports/`, `locks/`, `logs/`, `history.jsonl`) is stored in your OS user data directory:
> - **Linux:** `$XDG_DATA_HOME/klim` (default: `~/.local/share/klim`)
> - **macOS:** `~/Library/Application Support/klim`
> - **Windows:** `%LOCALAPPDATA%\klim`
>
> Override anytime with `KLIM_DATA_DIR`.

## 1. Install

Install from RubyGems:

```bash
gem install klim
klim doctor
```

Or run from source:

```bash
bundle install
bundle exec ruby test/audit_manager_test.rb
bundle exec exe/klim doctor
```

## 2. Check available headless agents

```bash
klim agents
```

Supported providers: `agy`, `claude`, `codex`, `opencode`, `gemini`, and `custom`.

## 3. Create and run your first job

Klim does not ship built-in prompts or sample jobs. Pass instructions directly with `--prompt "..."`, or save reusable prompts first with `klim prompts create` and reference them via `--prompt-id <id>`.

```bash
klim jobs create \
  --id my-repo-audit \
  --name "My Repo Nightly Audit" \
  --repo /path/to/your/repo \
  --agent claude \
  --prompt "Perform a read-only audit of this repository and summarize key findings in Markdown."

# Safe dry-run (does not invoke external AI CLI)
klim run my-repo-audit --dry-run

# Real execution
klim run my-repo-audit

# Read the latest Markdown report
klim reports my-repo-audit
```

## 4. Enable user-level scheduling

```bash
# Preview OS-native schedule (crontab on Linux, launchd on macOS, schtasks on Windows)
klim schedule preview

# Install into your user scheduler
klim schedule install

# Inspect active user schedules
klim schedule status
```

## 5. Optional local Web UI

```bash
klim ui
```

Open `http://127.0.0.1:4567`. Use the topbar `EN / TR` switcher or set `KLIM_LANG=tr` to switch language.

## 6. Shell completion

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

## 7. Agent skills (`skills.sh`)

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
- `klim` (`skills/klim/SKILL.md`): End-to-end headless CLI operations.
- `klim-scheduling` (`skills/klim-scheduling/SKILL.md`): Cross-platform scheduling and troubleshooting.

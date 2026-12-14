# Getting started

English | [Türkçe](getting-started.tr.md)

This guide covers installing Klim, running your first headless job, reading reports, and enabling user-level scheduling.

## 1. Install

```bash
gem install klim
klim doctor
```

From source:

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

## 3. Create and run your first job (headless)

`--prompt-id repo-audit` uses one of the four built-in prompts seeded on first run (`repo-audit`, `weekly-changes`, `security-check`, `docs-sync`). Run `klim prompts list` to inspect them, or pass custom instructions directly with `--prompt "..."`.

```bash
klim jobs create \
  --id my-repo-audit \
  --name "My Repo Nightly Audit" \
  --repo /path/to/your/repo \
  --agent claude \
  --prompt-id repo-audit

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

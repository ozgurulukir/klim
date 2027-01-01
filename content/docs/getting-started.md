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

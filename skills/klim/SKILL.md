---
name: klim
description: Operates the Klim headless CLI (`klim`) to create, schedule, run, and inspect multi-repo coding-agent jobs, reusable prompts, run history, and Markdown reports across Linux, macOS, and Windows. Use when the user asks to automate repo audits, schedule coding agents (agy, claude, codex, opencode, gemini, custom), run `klim` headless commands, inspect job reports, or diagnose Klim setup.
license: MIT
compatibility: Requires Ruby >= 3.1 and the `klim` gem (`gem install klim`).
metadata:
  author: ozgurulukir
  version: "0.2.2"
  homepage: https://github.com/ozgurulukir/klim
---

# Klim Headless CLI

Use `klim` to manage and execute headless coding-agent jobs across local Git repositories without opening a browser or requiring root privileges.

## 1. Verify installation and environment

Always check availability before running mutations:

```bash
klim doctor --json
```

If `klim` is not installed:

```bash
gem install klim
klim doctor
```

Inspect available headless coding-agent CLIs in `PATH`:

```bash
klim agents --json
```

## 2. Core workflows

### Create and dry-run a job

Choose `--source` explicitly only when a custom script is needed:

| `--source` | Stored script | When to use |
|---|---|---|
| `prompt` *(default, recommended)* | None | Standard agent tasks. Runs directly in Ruby across Linux, macOS, and Windows (no Bash required). |
| `inline` | `<data_dir>/scripts/<job_id>.sh` | One-off wrapper script for custom pre/post steps or conditional logic (pass `--inline-file <path>`). |
| `file` | Existing script path | Shared script reused across jobs (`.sh`, `.ps1`, `.bat`, `.cmd`; pass `--script <path>`). |

```bash
# Recommended: prompt-only (cross-platform, no script needed)
klim jobs create --id my-repo-audit --name "My Repo Audit" --repo "<repo_path>" --agent claude --prompt-id repo-audit --cron "0 2 * * *" --json

# Optional: job-specific inline wrapper script
klim jobs create --id custom-inline --name "Custom Inline" --repo "<repo_path>" --source inline --inline-file "<script_path>" --json

# Optional: shared/external script file (.sh, .ps1, .bat, .cmd)
klim jobs create --id shared-file --name "Shared Script" --repo "<repo_path>" --source file --script "<script_path>" --json

# Always dry-run first to verify config and report output safely
klim run my-repo-audit --dry-run --json
```

### Execute jobs and read reports

```bash
# Run a single job (machine-readable JSON)
klim run my-repo-audit --json

# Run all enabled jobs sequentially
klim run --all --json

# Print latest Markdown report to stdout
klim reports my-repo-audit

# Print only the latest report file path
klim reports my-repo-audit --path
```

### Manage jobs and reusable prompts

```bash
klim jobs list --json
klim jobs show <job_id> --json
klim jobs enable <job_id>
klim jobs disable <job_id>
klim jobs delete <job_id>

klim prompts list --json
klim prompts show <prompt_id> --json
klim prompts create --id pr-check --title "PR Check" --content "Review recent changes read-only." --json
klim prompts delete <prompt_id>
```

### Inspect status and history

```bash
klim status --json
klim history --job my-repo-audit --status error --limit 10 --json
```

### Manage user-level schedules

```bash
klim schedule preview
klim schedule install
klim schedule status
klim schedule remove
```

### Shell completions

```bash
# Bash / Zsh / Fish / PowerShell
eval "$(klim completion bash)"
eval "$(klim completion zsh)"
klim completion fish | source
klim completion pwsh | Out-String | Invoke-Expression
```

## 3. Guardrails for agents

- **Prefer `--json`** on all read/run commands so output is deterministic and easy to parse.
- **Dry-run first (`--dry-run`)** after creating or modifying a job before invoking paid/slow AI CLIs.
- **Check exit codes:** `0` = success (or `skipped_locked`), `1` = job `error` or `timeout`, `2` = invalid usage or `ValidationError`.
- **Never touch system directories:** Klim operates strictly in the user data directory (`$XDG_DATA_HOME/klim`, `~/Library/Application Support/klim`, `%LOCALAPPDATA%\klim`, or `KLIM_DATA_DIR`).
- **Keep CLI commands canonical English:** Use `--lang tr` or `KLIM_LANG=tr` only if localized seeds/UI are requested; CLI subcommands and flags are always English.

For full option flags, environment variables, and JSON schemas, read [references/cli-reference.md](references/cli-reference.md).

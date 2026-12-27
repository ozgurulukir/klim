---
name: klim
description: Operates the Klim headless CLI (`klim`) to create, update, chain, schedule, run, and inspect multi-repo coding-agent jobs, linear job chains (`klim-handoff`), reusable prompts, run history, and Markdown reports across Linux, macOS, and Windows. Use when the user asks to automate repo audits, chain multiple agents (e.g., 2nd opinion / audit-to-action), edit a saved job, chain, or prompt in place, schedule coding agents (agy, claude, codex, opencode, gemini, custom), run `klim` headless commands, inspect job reports, clean up stale worktrees, or diagnose Klim setup.
license: MIT
compatibility: Requires Ruby >= 3.2 and the `klim` gem (`gem install klim`).
metadata:
  author: ozgurulukir
  version: "0.12.1"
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
| `inline` | `<data_dir>/scripts/inline/<job_id>.sh` (POSIX) / `.ps1` (Windows) | One-off wrapper script for custom pre/post steps or conditional logic (pass `--inline-file <path>`). |
| `file` | Existing script path | Shared script reused across jobs (`.sh`, `.ps1`, `.bat`, `.cmd`; pass `--script <path>`). |

```bash
# Recommended: prompt-only read-only audit (cross-platform, no script needed; pass --prompt or a saved --prompt-id)
klim jobs create --id my-repo-audit --name "My Repo Audit" --repo "<repo_path>" --agent claude --prompt "Perform a read-only audit of this repository and summarize key findings in Markdown." --cron "0 2 * * *" --json

# Optional: isolated Git worktree write mode for automated fixes/implementations (commits locally to klim/<job>/<ts>, never pushes)
# Add --base-ref <revspec> (e.g. origin/main, tag, or commit) to cut the branch from a specific ref instead of HEAD;
# Klim never fetches, so remote-tracking refs reflect the last git fetch.
klim jobs create --id my-repo-fix --name "My Repo Fix" --repo "<repo_path>" --agent claude --workspace worktree_write --base-ref origin/main --prompt "Fix failing tests in this isolated worktree and run the test suite." --json
# Explicit opt-in for remote push/PR/merge on isolated klim/... branches (reuses branch across chain steps on the same repo):
klim jobs create --id my-repo-pr --name "My Repo Autonomous PR" --repo "<repo_path>" --agent claude --workspace worktree_autonomous --prompt "Resolve the issue, run tests, push this klim/... branch, and open a draft PR." --json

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

### Chain jobs linearly with structured `klim-handoff`

Link existing jobs sequentially across the same or different agents (for example, an `agy` audit followed by an `opencode` second opinion):

```bash
# Create a linear chain (handoff: best_effort [default] or strict)
klim chains create \
  --id audit-second-opinion \
  --name "Audit -> Second Opinion" \
  --steps job-audit,job-review \
  --cron "0 3 * * *" \
  --handoff best_effort \
  --json

# Dry-run first, then execute
klim chains run audit-second-opinion --dry-run --json
klim chains run audit-second-opinion --json

# Inspect chain runs and per-step handoff artifacts
klim chains list --json
klim chains runs audit-second-opinion --limit 5 --json
```

How `klim-handoff` and worktree chains work:

- Create resources in order: `klim prompts create` -> `klim jobs create` -> `klim chains create` (use `--disabled` for manual-trigger or test chains so they do not run on cron unexpectedly).
- Klim appends a compact output contract to chained steps asking the agent to finish its Markdown report with a fenced ```` ```json klim-handoff ```` block (`continue`, `severity`, `summary`, `next_focus`, `data`).
- Klim parses the block and writes `<data_dir>/chains/<chain_id>/runs/<run_id>/step-NN-<job_id>/{input.json, handoff.json}` plus `manifest.json` and `latest.json` (never touching target repos).
- Returning `"continue": false` cleanly stops remaining steps (`skipped_by_handoff`), saving tokens.
- **Worktree branch flow:** On the same repo, `worktree_write` bases new branches on the latest chain branch (local-only, never pushes). `worktree_autonomous` (use ONLY when the user explicitly requests push/PR/merge automation) **reuses the exact same `klim/...` branch** across consecutive steps so follow-up fixes update the same PR; intermediate `read_only` steps receive `KLIM_PREV_WORKTREE_BRANCH`. `--mode` is rejected in `agent_args` as a sandbox/approval override; Klim automatically appends `--mode accept-edits` for `agy` in `worktree_write`/`worktree_autonomous` modes. For autonomous shell commands (`git push`, `gh pr`), grant shell permissions in the agent's own CLI/settings rather than `agent_args`.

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

klim chains enable <chain_id>
klim chains disable <chain_id>
klim chains delete <chain_id>
```

Edit a saved record in place with `update` (only passed flags change; passing no change flag is a usage error):

```bash
# Preview first: --dry-run validates the merged record exactly like a real save
klim jobs update <job_id> --cron "15 3 * * *" --dry-run --json
klim jobs update <job_id> --timeout 600 --json
klim chains update <chain_id> --handoff strict --json
klim prompts update <prompt_id> --title "New Title" --json
```

- An invalid merged value (for example a malformed `--cron`) exits `2` with nothing printed or written; a valid `--dry-run` prints the raw merged record and writes nothing.
- Escalating `--workspace` on `jobs update` requires `--confirm-workspace-mode`; `--inline-file` implies `--source inline` and `--script` implies `--source file`.

### Inspect status and history

```bash
klim status --json
klim history --job my-repo-audit --status error --limit 10 --json
```

### Clean stale worktrees

Remove ephemeral worktrees left by finished or interrupted runs (review the dry-run summary before removing):

```bash
klim gc --dry-run --json
klim gc --json
```

### Manage user-level schedules

`klim cron ...` runs the same command as `klim schedule ...` (the two names are aliases).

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

- **Prefer `--json`** on all read/run commands so output is deterministic and easy to parse: `klim run --json` emits NDJSON (one compact JSON object per line; empty stdout when no jobs ran), while other `--json` commands emit one JSON value (object, or array with `[]` when empty for list commands).
- **Dry-run first (`--dry-run`)** after creating or modifying a job before invoking paid/slow AI CLIs.
- **Edit records through the CLI:** Change saved jobs, chains, and prompts with `klim jobs|chains|prompts update` (preview with `--dry-run` first); keep the store JSON under `<data_dir>` untouched by hand.
- **Check exit codes:** `0` = success (or `skipped_locked`), `1` = job or chain run `error`/`timeout`, scheduler failure, unwritable data dir (`doctor`), failed stale worktree removal (`gc`), or no recorded runs for an existing chain (`chains runs`), `2` = invalid usage or `ValidationError`.
- **Never touch system directories:** Klim operates strictly in the user data directory (`$XDG_DATA_HOME/klim`, `~/Library/Application Support/klim`, `%LOCALAPPDATA%\klim`, or `KLIM_DATA_DIR`).
- **Keep CLI commands canonical English:** Use `--lang tr` or `KLIM_LANG=tr` only if localized CLI messages/UI are requested; CLI subcommands and flags are always English.

For full option flags, environment variables, and JSON schemas, read [references/cli-reference.md](references/cli-reference.md).

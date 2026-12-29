---
title: Configuration
description: Environment variables, script variables, fixed defaults, and OS user data directory layout.
category: Reference
order: 5
lang: en
kind: doc
source_doc: docs/config-reference.md
---
# Configuration reference

## Environment variables

Klim reads standard OS environment variables directly (no `.env` auto-loading, so running `klim` inside another repository never leaks that repository's `.env` file).

```bash
# Linux / macOS (bash, zsh)
export KLIM_LANG=en
export KLIM_DATA_DIR="$HOME/.local/share/klim"
```

```powershell
# Windows (PowerShell)
$env:KLIM_LANG = "en"
$env:KLIM_DATA_DIR = "$env:LOCALAPPDATA\klim"
```

| Variable | Default | Purpose |
|---|---|---|
| `KLIM_DATA_DIR` | Linux: `~/.local/share/klim`, macOS: `~/Library/Application Support/klim`, Windows: `%LOCALAPPDATA%\klim` | Root directory for all runtime state. |
| `AUDIT_DATA_DIR` | Same as `KLIM_DATA_DIR` | Legacy alias used only when `KLIM_DATA_DIR` is unset or blank. |
| `KLIM_LANG` | `en` | Default locale (`en` or `tr`) for CLI messages and Web UI fallback. |
| `KLIM_UI_HOST` (alias: `AUDIT_UI_HOST`) | `127.0.0.1` | Bind host for `klim ui`. |
| `KLIM_UI_PORT` (alias: `AUDIT_UI_PORT`) | `4567` | Listen port for `klim ui`. |
| `AUDIT_DEFAULT_AGENT_TYPE` | `agy` | Default headless agent provider for new jobs. |
| `AUDIT_DEFAULT_AGENT_BIN` | Provider default | Default agent CLI binary or path. **Trusted input only:** bare executable name or absolute path under a trusted root (`PATH`, data dir, or install dir). |
| `AUDIT_DRY_RUN` | `0` | When `1`, generates a safe no-op preview report without invoking external AI CLIs, creating worktrees, inspecting repos, or executing custom scripts. |
| `KLIM_NO_UPDATE_CHECK` | unset | When `1` (`true`/`yes`/`on`), disables RubyGems update checks. |
| `KLIM_INLINE_REPORT_MAX_BYTES` | `16384` | Caps inlined `context_report_path` report bodies appended to agent prompts. |
| `KLIM_DRAFT_TIMEOUT_SEC` | `120` | Timeout in seconds for read-only AI form drafting (`1..86400`). |
| `KLIM_COMMIT_USER_NAME` / `KLIM_COMMIT_USER_EMAIL` | unset | Optional commit identity pin used only for Klim's own finalize commit in worktree modes. |
| `KLIM_NO_COMMIT_TRAILERS` | unset | When `1`, adds a prompt rule forbidding `Co-Authored-By:` / `Signed-off-by:` trailers and changing commit identity. |
| `KLIM_REQUIRE_CLEAN_REPO` | unset (warn only) | Opt-in security-adjacent knob for worktree runs: warns by default on a dirty working tree, a non-default branch, or a detached HEAD / unknown branch (where the worktree base may fall back to the default branch or `HEAD` unless a chain or `base_ref` override applies). When `1`, refuses to start and persists an `error` run record with remediation instead of cutting a worktree — a clean detached HEAD is not an exception (check out the default branch or set `KLIM_REQUIRE_CLEAN_REPO=0`). Also available as `klim run --require-clean` / `klim chains run --require-clean`. Ignored in dry-run. |

## Script environment variables (`inline` and `file` modes)

When executing a job with `source_type: "inline"` or `"file"`, `Runner` sets `cwd` to `repo_dir` and passes these variables (not needed for default `source_type: "prompt"` jobs):

| Variable | Source | Meaning |
|---|---|---|
| `AUDIT_JOB_ID`, `AUDIT_JOB_NAME` | `job` | Unique job ID and display name |
| `AUDIT_REPO_DIR` | `job["repo_dir"]` | Absolute target repository path |
| `AUDIT_AGENT_TYPE`, `AUDIT_AGENT_BIN`, `AUDIT_AGENT_MODEL`, `AUDIT_AGENT_ARGS` | `job` | Configured provider, binary/path, optional model, and extra flags |
| `AUDIT_PROMPT` | `job["audit_prompt"]` | Task prompt text configured on the job |
| `KLIM_CHAIN_ID`, `KLIM_CHAIN_RUN_ID`, `KLIM_CHAIN_STEP_INDEX`, `KLIM_CHAIN_TOTAL_STEPS` | `ChainRunner` | Set only when executing as part of a chain |
| `KLIM_CHAIN_INPUT_FILE`, `KLIM_PREV_JOB_ID`, `KLIM_PREV_STATUS`, `KLIM_PREV_REPORT_FILE`, `KLIM_PREV_HANDOFF_FILE`, `KLIM_PREV_WORKTREE_BRANCH` | `ChainRunner` | Previous chain step's input/output artifacts |
| `AUDIT_WORKSPACE_MODE`, `AUDIT_WORKTREE_DIR`, `AUDIT_WORKTREE_BRANCH`, `AUDIT_SOURCE_REPO_DIR`, `AUDIT_BASE_REF` | `Runner` | Workspace mode and worktree metadata |
| `KLIM_CHAIN_PROMPT_SUFFIX` | `ChainRunner` | Previous-step context and `klim-handoff` contract appended to script-job prompts |

**Cross-platform script execution:**
- On Linux/macOS: runs directly if executable, otherwise via `/bin/bash <script>`.
- On Windows: `.ps1` via `pwsh -NoProfile -File`, `.bat`/`.cmd` via `cmd.exe /c`, and `.sh` via `bash`.

## Fixed defaults

Source: `lib/audit_manager/config.rb`

| Constant | Value | Purpose |
|---|---|---|
| `DEFAULT_TIMEOUT_SEC` | `300` | Default job timeout in seconds (`1..86400`). |
| `DEFAULT_CRON_EXPR` | `0 2 * * *` | Default schedule when `cron_expr` is left empty. |
| `DEFAULT_AGENT_TYPE` | `agy` | Default provider when `AUDIT_DEFAULT_AGENT_TYPE` is unset. |
| `DEFAULT_WORKSPACE_MODE` | `read_only` | Safe default mode. |
| `DEFAULT_SOURCE_TYPE` | `prompt` | Default execution mode (direct Ruby, no shell script). |
| `DEFAULT_HANDOFF_MODE` | `best_effort` | Default chain handoff validation mode. |
| `DEFAULT_JOB_ENABLED` | `false` | Persisted jobs start paused unless explicitly enabled. |
| `DEFAULT_CHAIN_ENABLED` | `true` | Chains start active unless paused. |
| `DEFAULT_CHAIN_STOP_ON_ERROR` | `true` | Chains halt on a failed step by default. |
| `DEFAULT_INLINE_REPORT_MAX_BYTES` | `16384` | Default cap for inlined report context. |
| `DEFAULT_DRAFT_TIMEOUT_SEC` | `120` | Default timeout for AI form drafting. |

## Data directory layout

| Path | Contents |
|---|---|
| `<data_dir>/jobs.json` | Configured job definitions |
| `<data_dir>/prompts.json` | Reusable prompt library |
| `<data_dir>/chains.json` | Linear job chain definitions |
| `<data_dir>/chains/<id>/latest.json` | Pointer to the latest `chain_run_id` |
| `<data_dir>/chains/<id>/runs/<run_id>/manifest.json` | Chain run summary and step statuses |
| `<data_dir>/chains/<id>/runs/<run_id>/step-NN-<job_id>/{input.json,handoff.json}` | Per-step input context and parsed `klim-handoff` JSON |
| `<data_dir>/worktrees/` | Ephemeral Git worktrees (cleaned up after each run) |
| `<data_dir>/worktree_meta/<short-dir>.json` | Worktree manifest for lookup and stale-worktree GC |
| `<data_dir>/scripts/*.sh` (`.ps1` on Windows) | Library scripts (`ScriptStore`) |
| `<data_dir>/scripts/inline/<job_id>.sh` (`.ps1`) | Saved `inline` job scripts |
| `<data_dir>/reports/audit-<id>-YYYYMMDD-HHMMSS.md` | Timestamped Markdown reports |
| `<data_dir>/reports/audit-<id>-YYYYMMDD-HHMMSS.err.log` | Captured `stderr` (written only when non-empty) |
| `<data_dir>/reports/latest-<id>.md` | Symlink (or copy fallback on Windows) to latest report |
| `<data_dir>/locks/<job_id>.lock` | Per-job non-blocking `flock` run lock |
| `<data_dir>/locks/chain-<chain_id>.lock` | Per-chain non-blocking `flock` run lock |
| `<data_dir>/locks/_worktree_gc.lock` | Exclusive lock serializing `klim gc` runs |
| `<data_dir>/logs/ui-spawn.log`, `cron.log` | Background UI and scheduled execution logs |
| `<data_dir>/history.jsonl` | Append-only run history log |
| `<data_dir>/update_check.json` | 24-hour cached RubyGems version check |

---
title: CLI & API Reference
description: CLI commands, JSON/NDJSON contracts, exit codes, HTTP endpoints, and JSON/JSONL schemas.
category: Reference
order: 4
lang: en
kind: doc
source_doc: docs/api-and-data-contracts.md
---
# CLI & API reference

This document defines Klim's CLI commands, exit codes, HTTP endpoints, and file-based JSON/JSONL schemas.

## CLI commands

Global option: `--lang <en|tr>` (or `KLIM_LANG=en|tr`). Default is canonical English (`en`).

| Command | Purpose | Key Options |
|---|---|---|
| `klim run [JOB_ID]` | Run one job or all enabled jobs | `--all`, `--dry-run`, `--json` |
| `klim status` | Show summary metrics and active data directory | `--json` |
| `klim doctor` | Diagnose OS, Ruby, data dir, Git, scheduler, and agents | `--json`, `--no-update-check` |
| `klim jobs <action>` | Manage jobs (`list`, `show`, `create`, `update`, `delete`, `enable`, `disable`) | `--id`, `--name`, `--repo`, `--agent`, `--prompt-id`, `--source`, `--workspace`, `--base-ref`, `--confirm-workspace-mode`, `--dry-run`, `--json` |
| `klim chains <action>` | Manage and run linear job chains (`list`, `show`, `create`, `update`, `delete`, `enable`, `disable`, `run`, `runs`) | `--id`, `--name`, `--steps`, `--cron`, `--handoff`, `--stop-on-error`, `--continue-on-error`, `--dry-run`, `--json` |
| `klim prompts <action>` | Manage reusable prompts (`list`, `show`, `create`, `update`, `delete`) | `--id`, `--title`, `--content`, `--file`, `--dry-run`, `--json` |
| `klim agents` | List supported headless agents and local installation status | `--json` |
| `klim history` | Inspect run history | `--job`, `--status`, `--limit`, `--json` |
| `klim reports [JOB_ID]` | Print latest report content or list report paths | `--path` |
| `klim schedule <action>` (alias: `cron`) | Manage user-level scheduler (`preview`, `install`, `remove`, `status`) | None |
| `klim gc` | Remove stale ephemeral worktrees without touching active locked runs | `--dry-run`, `--json` |
| `klim ui` | Start optional local Web UI | `--host`, `--port` |
| `klim completion <shell>` | Print shell completion script | `bash`, `zsh`, `fish`, `pwsh` |
| `klim version` | Print version, or check RubyGems for a newer release | `--check`, `--json` |

### JSON output contracts

- `klim run --json` emits **NDJSON**: one compact JSON object per executed job (one line each), and empty stdout when no jobs ran. `--all` runs every enabled job sequentially and emits one line per job.
- All other `--json` commands emit a single pretty-printed JSON value: an object for single-record commands (`status`, `doctor`, `version`, `jobs show|create|update|delete|enable|disable`, `chains show|create|update|delete|enable|disable|run`, `prompts show|create|update|delete`, `gc`), and an array (`[]` when empty) for list commands (`jobs list`, `chains list`, `chains runs`, `prompts list`, `agents`, `history`).
- `--json` is accepted by every action of `jobs`, `chains`, and `prompts`, including `delete`, `enable`, and `disable`.

### Exit codes

- `0`: Command succeeded, or all executed jobs finished with `ok` / `skipped_locked`.
- `1`: One or more jobs finished with `error` or `timeout`, a chain run ended with `error` or `timeout`, a scheduler command failed, `klim doctor` found the data directory unwritable, `klim gc` failed to remove a stale worktree or orphan hooks dir, or `klim chains runs <CHAIN_ID>` found no recorded runs (emits `[]` with `--json`).
- `2`: Unknown command, invalid flags, unsupported shell, or `ValidationError`.

### CLI argument validation

- `--version` / `-v` is global-only; subcommands reject it with exit code `2` (use `klim version` or `klim --version`).
- Numeric options (`--timeout`, `--limit`, `--port`) accept decimal digits only (base 10): `0x10` is rejected and `010` means `10`.
- `--prompt-id` and `--prompt` are mutually exclusive in `klim jobs create` and `klim jobs update`; unknown options and extra positional arguments are rejected with exit code `2`.
- `klim jobs|chains|prompts update <id>` edits a saved record in place: omitted flags leave stored fields untouched, `--dry-run` previews without writing, and workspace-mode escalations require `--confirm-workspace-mode`.

## HTTP endpoints (`klim ui`, default `http://127.0.0.1:4567`)

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/` | Dashboard summary, jobs table, live status, filterable runs |
| `GET` | `/lang/:locale` | Switch UI locale (`en` or `tr`) via `klim_lang` cookie |
| `GET` | `/health` | Health check JSON (`{"status":"ok","jobs_count":...}`) |
| `GET` | `/api/status` | Running job IDs, total runs, last run timestamp |
| `GET` | `/api/agents` | Supported headless agent profiles and local availability |
| `GET` | `/api/prompts` | Saved prompts JSON array |
| `POST` | `/api/repo-inspect` | Inspect local directory Git status, branch, and commit (`path` param; same-origin required; requires Git >= 2.31) |
| `POST` | `/api/script-check` | Validate script syntax (`.sh` via `bash -n`, `.ps1` via PowerShell parser) |
| `POST` | `/api/jobs` | Provision one or more jobs from JSON (human-approved batch creation) |
| `POST` | `/api/jobs/draft`, `/api/chains/draft`, `/api/prompts/draft`, `/api/scripts/draft` | Read-only local-agent AI form autofill drafts via `AgentDrafter` |
| `GET`/`POST` | `/jobs/*` | Job create, edit, toggle, delete, background run, and run-all |
| `GET`/`POST` | `/chains/*` | Chain list, create/edit, toggle, delete, background run, and run/handoff inspection |
| `GET`/`POST` | `/prompts/*` | Prompt Library CRUD |
| `GET`/`POST` | `/scripts/*` | Script Library CRUD |
| `GET`/`POST` | `/reports`, `/reports/delete`, `/reports/bulk_delete` | Reports Archive, sanitized HTML/raw download viewer, and safe deletion |
| `GET`/`POST` | `/system`, `/system/check-updates` | Environment diagnostics (`klim doctor`) and update checks |
| `GET`/`POST` | `/cron`, `/cron/install`, `/cron/remove` | User-level scheduler preview, status, install, and remove |
| `GET`/`POST` | `/logs`, `/logs/:key/clear` | Tail and clear runtime logs (`ui-spawn`, `cron`) |

## Data schemas

### Job (`<data_dir>/jobs.json`)

- `id` (string, required): `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`
- `name` (string, required): Display name
- `enabled` (boolean, default `false`): Included in `klim run --all` and scheduler
- `repo_dir` (string, required): Target local repository path
- `workspace_mode` (string, default `read_only`): `read_only`, `worktree_write`, or `worktree_autonomous`
- `base_ref` (string, optional, default `""`): Revspec the isolated branch is cut from when no earlier chain step supplies a branch (priority: continued chain branch &gt; previous step's worktree branch &gt; `base_ref` &gt; `HEAD`)
- `agent_type` (string, default `agy`): `agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`
- `agent_bin`, `agent_model`, `agent_args` (string, optional)
- `source_type` (string, default `prompt`): `prompt`, `inline`, or `file`
- `script_path` (string, optional): Required for `file`, auto-managed for `inline`, `null` for `prompt`
- `audit_prompt` (string): Prompt text sent to the agent
- `context_report_path` (string, optional): Saved `.md` report appended to the prompt (capped by `KLIM_INLINE_REPORT_MAX_BYTES`)
- `timeout_sec` (integer, default `300`, range `1..86400`)
- `report_dir` (string, default `<data_dir>/reports`)
- `cron_expr` (string, default `0 2 * * *`)

### HistoryRecord (`<data_dir>/history.jsonl`)

One JSON object per line: `run_id`, `timestamp`, `job_id`, `job_name`, `repo_dir`, `workspace_mode`, `agent_type`, `source_type`, `duration_sec`, `exit_code`, `status` (`ok`, `error`, `timeout`, `skipped_locked`, `interrupted`), `dirty_tree`, `commit` (`hash`, `message`), `report_file`, optional worktree fields (`worktree_branch`, `changed_files_count`, `worktree_base_ref`, `worktree_base_source`), and optional chain fields (`chain_id`, `chain_run_id`, `step_index`).

### Chain (`<data_dir>/chains.json`)

- `id` (string, required): `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`
- `name` (string, required): Display name
- `description` (string, optional)
- `enabled` (boolean, default `true`): Included in OS scheduler when `cron_expr` is non-empty
- `steps` (array of strings, required): Ordered list of existing `job_id`s
- `cron_expr` (string, optional): 5-field cron expression
- `stop_on_error` (boolean, default `true`): Halt remaining steps on failure
- `handoff_mode` (string, default `best_effort`): `best_effort` or `strict`

### Structured handoff envelope (`klim-handoff`)

Agents running inside a chain append a fenced JSON block at the end of their Markdown report:

```json
{
  "continue": true,
  "severity": "info|low|medium|high|critical",
  "summary": "Concise summary for the next step",
  "next_focus": ["Specific file or finding to verify"],
  "data": {}
}
```

Setting `"continue": false` stops subsequent steps cleanly (`stop_reason: "stopped_by_handoff"`, remaining steps marked `skipped_by_handoff`).

# API and data contracts

English | [Türkçe](api-and-data-contracts.tr.md)

This document defines Klim's CLI commands, exit codes, HTTP endpoints, and file-based JSON/JSONL schemas.

## CLI commands

Global option: `--lang <en|tr>` (or `KLIM_LANG=en|tr`). Default is canonical English (`en`).

| Command | Purpose | Key Options |
|---|---|---|
| `klim run [JOB_ID]` | Run one job or all enabled jobs | `--all`, `--dry-run`, `--json` |
| `klim status` | Show summary metrics and active data directory | `--json` |
| `klim doctor` | Diagnose OS, Ruby, data dir, Git, scheduler, and agents | `--json` |
| `klim jobs <action>` | Manage jobs (`list`, `show`, `create`, `delete`, `enable`, `disable`) | `--id`, `--name`, `--repo`, `--agent`, `--prompt-id`, `--source`, `--json` |
| `klim chains <action>` | Manage and run linear job chains (`list`, `show`, `create`, `delete`, `enable`, `disable`, `run`, `runs`) | `--id`, `--name`, `--steps`, `--cron`, `--handoff`, `--continue-on-error`, `--dry-run`, `--json` |
| `klim prompts <action>` | Manage reusable prompts (`list`, `show`, `create`, `delete`) | `--id`, `--title`, `--content`, `--file`, `--json` |
| `klim agents` | List supported headless agents and local installation status | `--json` |
| `klim history` | Inspect run history | `--job`, `--status`, `--limit`, `--json` |
| `klim reports [JOB_ID]` | Print latest report content or list report paths | `--path` |
| `klim schedule <action>` (alias: `cron`) | Manage user-level scheduler (`preview`, `install`, `remove`, `status`) | None |
| `klim ui` | Start optional local Web UI | `--host`, `--port` |
| `klim completion <shell>` | Print shell completion script | `bash`, `zsh`, `fish`, `pwsh` |
| `klim version` | Print version | None |

### Exit codes

- `0`: Command succeeded, or all executed jobs finished with `ok` / `skipped_locked`.
- `1`: One or more jobs finished with `error` or `timeout`, or scheduler command failed.
- `2`: Unknown command, invalid flags, unsupported shell, or `ValidationError`.

## HTTP endpoints (`klim ui`, default `http://127.0.0.1:4567`)

| Method | Path | Purpose |
|---|---|---|
| GET | `/` | Dashboard summary, jobs table, live status, filterable runs |
| GET | `/lang/:locale` | Switch UI locale (`en` or `tr`) via `klim_lang` cookie |
| GET | `/health` | Health check JSON (`{"status":"ok","jobs_count":...}`) |
| GET | `/api/status` | Running job IDs, total runs, last run timestamp |
| GET | `/api/agents` | Supported headless agent profiles and local availability |
| GET | `/api/prompts` | Saved prompts JSON array |
| GET | `/api/repo-inspect?path=...` | Inspect local directory Git status, branch, and commit |
| POST | `/api/script-check` | Validate Bash syntax (`bash -n`) |
| POST | `/api/jobs` | Provision one or more jobs from JSON (human-approved batch creation) |
| POST | `/api/jobs/draft`, `/api/chains/draft`, `/api/prompts/draft`, `/api/scripts/draft` | Read-only local-agent AI form autofill drafts via `AgentDrafter` |
| GET/POST | `/jobs`, `/jobs/new`, `/jobs/:id`, `/jobs/:id/toggle`, `/jobs/:id/delete`, `/jobs/:id/run`, `/jobs/run-all` | Job CRUD and background execution |
| GET/POST | `/chains`, `/chains/new`, `/chains/:id`, `/chains/:id/edit`, `/chains/:id/toggle`, `/chains/:id/delete`, `/chains/:id/run`, `/chains/:id/runs` | Linear chain CRUD, background execution, and step/handoff inspection |
| GET/POST | `/prompts`, `/prompts/new`, `/prompts/:id`, `/prompts/:id/delete` | Prompt Library CRUD |
| GET/POST | `/scripts`, `/scripts/new`, `/scripts/:name`, `/scripts/:name/delete` | Script Library CRUD |
| GET/POST | `/reports`, `/reports?file=...&view=raw&download=1`, `/reports/delete` | Reports Archive, sanitized HTML/raw download viewer, and safe delete |
| GET | `/system` | Environment diagnostics (`klim doctor`) and headless agent availability |
| GET/POST | `/cron`, `/cron/install`, `/cron/remove` | User-level scheduler management |
| GET/POST | `/logs`, `/logs/:key/clear` | Tail and clear `ui-spawn` / `cron` logs |

## Data schemas

### Job (`<data_dir>/jobs.json`)

- `id` (string, required): `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`
- `name` (string, required): Display name
- `enabled` (boolean, default `false`): Included in `klim run --all` and scheduler
- `repo_dir` (string, required): Target local repository path
- `workspace_mode` (string, default `read_only`): `read_only`, `worktree_write` (runs in an isolated `klim/<job_id>/<ts>` Git worktree branch, commits changes locally, never pushes, cleans up the worktree directory), or `worktree_autonomous` (opt-in isolated worktree mode that allows pushing the isolated `klim/...` branch and opening/updating/merging PRs via `gh`/`glab` while forbidding force-push and direct push to `main`/`master`; consecutive `worktree_autonomous` steps on the same repo in a chain reuse the existing `klim/...` branch)
- `agent_type` (string, default `agy`): `agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`
- `agent_bin`, `agent_model`, `agent_args` (string, optional)
- `source_type` (string, default `prompt`): `prompt`, `inline`, or `file`
- `script_path` (string, optional): Required for `file`, auto-managed for `inline`, `null` for `prompt`
- `audit_prompt` (string): Prompt text sent to the agent
- `timeout_sec` (integer, default `300`, range `1..86400`)
- `report_dir` (string, default `<data_dir>/reports`)
- `cron_expr` (string, default `0 2 * * *`)

### HistoryRecord (`<data_dir>/history.jsonl`)

One JSON object per line: `run_id`, `timestamp`, `job_id`, `job_name`, `repo_dir`, `agent_type`, `source_type`, `duration_sec`, `exit_code`, `status` (`ok`, `error`, `timeout`, `skipped_locked`), `dirty_tree`, `commit` (`hash`, `message`), `report_file`, and optional chain fields (`chain_id`, `chain_run_id`, `step_index`) when executed inside a chain.

### Chain (`<data_dir>/chains.json`)

- `id` (string, required): `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`
- `name` (string, required): Display name
- `description` (string, optional)
- `enabled` (boolean, default `true`): Included in OS scheduler when `cron_expr` is non-empty
- `steps` (array of strings, required): Ordered list of existing `job_id`s
- `cron_expr` (string, optional): 5-field cron expression for scheduled chain execution
- `stop_on_error` (boolean, default `true`): Halt remaining steps on `error`/`timeout`/`skipped_locked`
- `handoff_mode` (string, default `best_effort`): `best_effort` (fallback to report excerpt) or `strict` (fail step with `invalid_output` if valid `klim-handoff` JSON is missing)

### Structured handoff envelope (` ```json klim-handoff `)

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

Setting `"continue": false` stops subsequent steps cleanly (`stop_reason: "stopped_by_handoff"`, remaining steps marked `skipped_by_handoff`). Klim stores per-step artifacts under `<data_dir>/chains/<chain_id>/runs/<chain_run_id>/step-NN-<job_id>/{input.json, handoff.json}` and a run summary in `manifest.json` + `<data_dir>/chains/<chain_id>/latest.json`.

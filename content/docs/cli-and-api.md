---
title: CLI & API Reference
description: CLI commands, JSON/NDJSON contracts, exit codes, HTTP endpoints, and JSON/JSONL schemas.
category: Reference
order: 5
lang: en
kind: doc
source_doc: docs/api-and-data-contracts.md
---
# API and data contracts

This document defines Klim's CLI commands, exit codes, HTTP endpoints, and file-based JSON/JSONL schemas.

## CLI commands

Global option: `--lang <en|tr>` (or `KLIM_LANG=en|tr`). Default is canonical English (`en`).

| Command | Purpose | Key Options |
|---|---|---|
| `klim run [JOB_ID]` | Run one job or all enabled jobs | `--all`, `--dry-run`, `--fetch`, `--require-clean`, `--json` |
| `klim status` | Show summary metrics, active runs, and active data directory | `--json` |
| `klim locks` | Inspect active and stale job/chain lock files, optionally pruning only unheld locks | `--json`, `--prune` |
| `klim doctor` | Diagnose OS, Ruby, data dir, Git, scheduler, and agents | `--json`, `--no-update-check` |
| `klim jobs <action>` | Manage jobs (`list`, `show`, `create`, `update`, `delete`, `enable`, `disable`) | `--id`, `--name`, `--repo`, `--agent`, `--prompt-id`, `--source`, `--workspace`, `--base-ref`, `--confirm-workspace-mode`, `--dry-run`, `--json` (all actions) |
| `klim chains <action>` | Manage and run linear job chains (`list`, `show`, `create`, `update`, `delete`, `enable`, `disable`, `run`, `runs`, `validate`) | `--id`, `--name`, `--steps`, `--cron`, `--handoff`, `--max-duration`, `--preamble-file`, `--suffix-file`, `--stop-on-error`, `--continue-on-error`, `--strict`, `--dry-run`, `--exclusive`, `--fetch`, `--require-clean`, `--cleanup[=success\|always]`, `--check-refs`, `--file`, `--json` (all actions) |
| `klim prompts <action>` | Manage reusable prompts (`list`, `show`, `create`, `update`, `delete`) | `--id`, `--title`, `--content`, `--file`, `--dry-run`, `--json` (all actions) |
| `klim agents` | List supported headless agents and local installation status | `--json` |
| `klim history` | Inspect run history | `--job`, `--status`, `--limit`, `--json` |
| `klim reports [JOB_ID]` | Print latest report content or list report paths | `--path` |
| `klim schedule <action>` (alias: `cron`) | Manage user-level scheduler (`preview`, `install`, `remove`, `status`) | None |
| `klim gc` | Remove stale ephemeral worktrees without touching active locked runs | `--dry-run`, `--json` |
| `klim ui` | Start optional local Web UI | `--host`, `--port` |
| `klim completion <shell>` | Print shell completion script | `bash`, `zsh`, `fish`, `pwsh` |
| `klim version` | Print version, or check RubyGems for a newer release | `--check`, `--json` |

### JSON output contracts

- `klim run --json` emits NDJSON: one compact JSON object per executed job (one line each), and empty stdout when no jobs ran. `--all` runs every enabled job sequentially and emits one line per job.
- All other `--json` commands emit a single pretty-printed JSON value: an object for single-record commands (`status`, `doctor`, `version`, `jobs show|create|update|delete|enable|disable`, `chains show|create|update|delete|enable|disable|run`, `prompts show|create|update|delete`, `gc`), and an array (`[]` when empty) for list commands (`jobs list`, `chains list`, `chains runs`, `prompts list`, `agents`, `history`).
- `--json` is accepted by every action of `jobs`, `chains`, and `prompts`, including `delete`, `enable`, and `disable`, and by `klim locks`.
- `klim status --json` and `GET /api/status` include `active_runs`: an array of `{ "kind": "job"|"chain", "id": ..., "lock_file": ... }` for currently held (or unreadable/unknown) run locks; unknown probes add `"status": "unknown"` and are never reported as idle. Internal store locks are excluded. This key is additive and backward compatible.
- `klim locks --json` emits `{ "active": [...], "stale": [...] }` with the same entry shape plus `"active": true|false|null` (`null` for unknown probes), sorted by `lock_file`; `--prune` additionally reports `"pruned": <count>` and `"skipped": <count>` and removes only unheld (`:idle`) job/chain lock files by claiming `LOCK_EX | LOCK_NB` before unlinking.

### Exit codes

- `0`: Command succeeded, or all executed jobs finished with `ok` / `skipped_locked`.
- `1`: One or more jobs finished with `error` or `timeout`, a chain run ended with `error` or `timeout`, a scheduler command failed, `klim doctor` found the data directory unwritable, `klim gc` failed to remove a stale worktree or orphan hooks dir, `klim chains validate` found one or more error findings (warnings alone exit `0`), or `klim chains runs <CHAIN_ID>` found an existing chain with no recorded runs (emits `[]` with `--json`).
- `2`: Unknown command, invalid flags, unsupported shell, or `ValidationError` (including `klim chains create/update --strict` refusing to save on lint errors and `klim chains run --exclusive` contending on the global chain lock).

### CLI argument validation

- `--version` / `-v` is global-only; subcommands reject it with exit code `2` (use `klim version` or `klim --version`).
- Numeric options (`--timeout`, `--limit`, `--port`) accept decimal digits only (base 10): `0x10` is rejected and `010` means `10`, not `8`.
- `--prompt-id` and `--prompt` are mutually exclusive in `klim jobs create` and `klim jobs update`; unknown options and extra positional arguments are rejected with exit code `2`.
- `klim jobs|chains|prompts update <id>` edits a saved record in place: flags that are not passed leave the stored field untouched, and passing no change flag is a usage error (exit `2`). `--dry-run` prints the merged record without writing; `--json` prints the saved record. A workspace-mode escalation requires `--confirm-workspace-mode`, `--args` is validated against the agent-arg denylist, and updating a running job fails cleanly with exit `2` and no write. `--inline-file` implies `--source inline` and `--script` implies `--source file` (leaving `inline` removes the stored script, as in the web form); unlike the web form, the CLI can set `report_dir` because it runs on the operator's own machine. Chain updates never touch historical run manifests under `chains/<id>/runs/`.
- `klim chains validate <CHAIN_ID|--file PATH> [--check-refs] [--json]` is read-only: it reports sanitized `{ "severity", "code", "message", "hint", "job_id"?, "step_index"? }` findings split into `errors` and `warnings` with `ok` (no errors); `--file` lints a candidate chain JSON object before saving, and `--check-refs` resolves step `base_ref` values inertly via Git. `klim chains create/update --strict` runs the same lint before saving (including `--dry-run`) and refuses to save on error findings while printing warnings to stderr. `klim chains run --exclusive` holds `<data_dir>/locks/chains.lock` with `LOCK_EX` before the per-chain lock to serialize chain runs globally; normal runs hold it with `LOCK_SH`. Scheduled chain commands generated by the crontab/launchd/Task Scheduler backends do not pass `--exclusive`, so `--exclusive` only affects opt-in manual runs; the `cron_overlap` warning hint recommends staggering cron schedules or using an external ordering runner for scheduled chains.

## HTTP endpoints (`klim ui`, default `http://127.0.0.1:4567`)

| Method | Path | Purpose |
|---|---|---|
| GET | `/` | Dashboard summary, jobs table, live status, filterable runs |
| GET | `/lang/:locale` | Switch UI locale (`en` or `tr`) via `klim_lang` cookie |
| GET | `/health` | Health check JSON (`{"status":"ok","jobs_count":...}`) |
| GET | `/api/status` | Running job IDs, active runs, total runs, last run timestamp |
| GET | `/api/agents` | Supported headless agent profiles and local availability |
| GET | `/api/prompts` | Saved prompts JSON array |
| POST | `/api/repo-inspect` | Inspect local directory Git status, branch, and commit (`path` form param; same-origin required) |
| POST | `/api/script-check` | Validate script syntax (`.sh` via `bash -n`, `.ps1` via the PowerShell parser) |
| POST | `/api/jobs` | Provision one or more jobs from JSON (human-approved batch creation) |
| POST | `/api/jobs/draft`, `/api/chains/draft`, `/api/prompts/draft`, `/api/scripts/draft` | Read-only local-agent AI form autofill drafts via `AgentDrafter` |
| GET | `/jobs/new`, `/jobs/:id/edit` | Job create and edit forms |
| POST | `/jobs`, `/jobs/:id` | Create or update a job |
| POST | `/jobs/:id/toggle`, `/jobs/:id/delete`, `/jobs/:id/run`, `/jobs/run-all` | Enable/pause, delete, background run, or run all enabled jobs |
| GET | `/chains`, `/chains/new`, `/chains/:id/edit`, `/chains/:id/runs` | Chain list, create/edit forms, and run/handoff inspection |
| POST | `/chains`, `/chains/:id`, `/chains/:id/toggle`, `/chains/:id/delete`, `/chains/:id/run` | Chain create/update, enable/pause, delete, and background run |
| GET | `/prompts`, `/prompts/new`, `/prompts/:id/edit` | Prompt Library list and create/edit forms |
| POST | `/prompts`, `/prompts/:id`, `/prompts/:id/delete` | Prompt create, update, and delete |
| GET | `/scripts`, `/scripts/new`, `/scripts/:name/edit` | Script Library list and create/edit forms |
| POST | `/scripts`, `/scripts/:name`, `/scripts/:name/delete` | Script create, update, and delete |
| GET | `/reports`, `/reports?file=...&view=raw&download=1` | Reports Archive and sanitized HTML/raw download viewer |
| POST | `/reports/delete` | Safe report deletion |
| POST | `/reports/bulk_delete` | Safe bulk deletion of `report_files[]` (all paths validated before any deletion) |
| GET | `/system` | Environment diagnostics (`klim doctor`) and headless agent availability |
| POST | `/system/check-updates` | Force a RubyGems update check and redirect with a status notice |
| GET | `/cron` | User-level scheduler preview and status |
| POST | `/cron/install`, `/cron/remove` | Install or remove user-level scheduler entries |
| GET | `/logs` | Tail `ui-spawn` / `cron` logs |
| POST | `/logs/:key/clear` | Clear a runtime log |

`/api/repo-inspect` inspection requires git >= 2.31; submodule state and
transform-filter (e.g. Git LFS) normalization are ignored for safety, so such repos may report dirty.
The path must stay inside an allowed root: the Klim install root, a configured
job's `repo_dir`, or a local repository the job form would offer in its
quick-pick dropdown (`GitInspector.discover_local_repos`, e.g. a Git repo
directly under `~/Projects`). Containment is checked after `File.realpath`
resolution on both the requested path and each allowed root: existing paths
outside every allowed root are rejected with `403`, so merely containing a
`.git` directory is not authority.

## Data schemas

### Job (`<data_dir>/jobs.json`)

- `id` (string, required): `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`
- `name` (string, required): Display name
- `enabled` (boolean, default `false`): Included in `klim run --all` and scheduler
- `repo_dir` (string, required): Target local repository path
- `workspace_mode` (string, default `read_only`): `read_only`, `worktree_write` (runs in an isolated `klim/<job_id>/<ts>` Git worktree branch, commits changes locally, never pushes, cleans up the worktree directory), or `worktree_autonomous` (opt-in isolated worktree mode whose prompt tells the agent it may push the isolated `klim/...` branch and open/update/merge PRs via `gh`/`glab` but must not force-push or push directly to `main`/`master`; these are prompt instructions, not Git-level enforcement; consecutive `worktree_autonomous` steps on the same repo in a chain reuse the existing `klim/...` branch)
- `base_ref` (string, optional, default `""`): Worktree modes only — the revspec (branch, remote-tracking ref such as `origin/main`, tag, or commit) the isolated `klim/<job_id>/<ts>` branch is cut from when no earlier chain step supplies a branch. Empty means the repository's default branch (`origin/<branch>` from `refs/remotes/origin/HEAD`, else the local default branch), falling back to `HEAD` when no default branch is known. Priority at run time: continued chain branch > previous step's worktree branch > `base_ref` > default branch > `HEAD`. Klim never fetches on its own, so a remote-tracking ref is only as fresh as the last `git fetch`; opt in with `KLIM_FETCH_BEFORE_RUN=1` or `--fetch` to run inert `git fetch --prune origin` first. Resolution failures fail the run with a hint. The effective ref and its source are recorded in the run history (`worktree_base_ref`, `worktree_base_source`: `continue`, `prev`, `job`, `default_branch`, or `head`), the report's Worktree Summary (including `Default Branch`), and the `AUDIT_BASE_REF` env var for script jobs
- `agent_type` (string, default `agy`): `agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`
- `agent_bin`, `agent_model`, `agent_args` (string, optional)
- `source_type` (string, default `prompt`): `prompt`, `inline`, or `file`
- `script_path` (string, optional): Required for `file`, auto-managed for `inline`, `null` for `prompt`
- `audit_prompt` (string): Prompt text sent to the agent
- `context_report_path` (string, optional): Saved `.md` report whose body is appended to the prompt at run time (resolved through the report path guard; capped by `KLIM_INLINE_REPORT_MAX_BYTES`)
- `timeout_sec` (integer, default `300`, range `1..86400`)
- `report_dir` (string, default `<data_dir>/reports`)
- `cron_expr` (string, default `0 2 * * *`)

### HistoryRecord (`<data_dir>/history.jsonl`)

One JSON object per line: `run_id`, `timestamp`, `job_id`, `job_name`, `repo_dir`, `workspace_mode` (always emitted, defaults to `read_only`), `agent_type`, `source_type`, `duration_sec`, `exit_code`, `status` (`ok`, `error`, `timeout`, `skipped_locked`, `interrupted`), `default_branch` (from `refs/remotes/origin/HEAD` or local `HEAD`, `null` when unknown), `base_commit` (worktree base commit or inspected `HEAD` hash), `dirty_tree` (target repo working tree state), `commit` (`hash`, `message`), `report_file`, optional `worktree_branch`, `changed_files_count`, `worktree_base_ref`, and `worktree_base_source` (present when the run kept a worktree branch), and optional chain fields (`chain_id`, `chain_run_id`, `step_index`) when executed inside a chain. Chain run manifests and `klim chains runs <id> --json` step entries also carry `default_branch`, `base_commit`, and `dirty_tree` from each step's run record.

### Chain (`<data_dir>/chains.json`)

- `id` (string, required): `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`
- `name` (string, required): Display name
- `description` (string, optional)
- `enabled` (boolean, default `true`): Included in OS scheduler when `cron_expr` is non-empty
- `steps` (array of strings, required): Ordered list of existing `job_id`s
- `cron_expr` (string, optional): 5-field cron expression for scheduled chain execution
- `stop_on_error` (boolean, default `true`): Halt remaining steps on `error`/`timeout`/`skipped_locked`
- `handoff_mode` (string, default `best_effort`): `best_effort` (fallback to report excerpt) or `strict` (fail step with `invalid_output` if valid `klim-handoff` JSON is missing)
- `handoff_keys` (array of strings, default `[]`): Required top-level keys in every handoff envelope; enforced in `strict` mode only
- `handoff_data_keys` (array of strings, default `[]`): Required keys inside handoff `data`; enforced in `strict` mode only
- `prompt_preamble` (string, default `""`, max 16,384 bytes): Chain-level prompt text prepended before each step's prompt (`KLIM_CHAIN_PROMPT_PREAMBLE` for script jobs)
- `prompt_suffix` (string, default `""`, max 16,384 bytes): Chain-level prompt text inserted after previous-step context and before the `klim-handoff` output contract (`KLIM_CHAIN_PROMPT_SUFFIX` for script jobs)
- `max_duration_sec` (integer, default `0` = unlimited, range `0..604800`): Wall-clock budget for the whole chain run; a step that cannot fit in the remaining budget stops the chain with `stop_reason: "budget_exhausted"` and marks remaining steps `skipped` without changing `status` to `error`

### Repo profile (`<data_dir>/repos.json`)

A JSON object keyed by canonical repository path (`WorktreeManager.canonical_path`), written atomically under `<data_dir>/locks/repos.json.lock`. Each profile has `repo_dir`, `base_ref`, `default_branch`, `gh_slug` (`owner/repo` when set), `gates` (array of strings), `invariants` (array of strings), and `test_isolation` (string). String fields are capped at 4,096 bytes, arrays at 16 items of 512 bytes each, and each profile at 16,384 bytes.

`prompt_preamble`, `prompt_suffix`, and job `audit_prompt` (`AUDIT_PROMPT` for script jobs) expand `{{token}}` placeholders against `{{chain_id}}`, `{{step_index}}`, `{{total_steps}}`, `{{job_id}}`, and the current step's repo profile tokens `{{repo.gates}}`, `{{repo.base_ref}}`, `{{repo.default_branch}}`, `{{repo.gh_slug}}`, `{{repo.invariants}}`, `{{repo.test_isolation}}`. Array tokens join with `"\n- "` and a leading `"- "` (empty when the array is empty). Unknown or missing tokens stay literal so existing prompts are unaffected.

### Structured handoff envelope (`klim-handoff`)

Agents running inside a chain append a fenced JSON block at the end of their Markdown report:

```json
{
  "continue": true,
  "severity": "info|low|medium|high|critical",
  "summary": "Concise summary for the next step",
  "next_focus": ["Specific file or finding to verify"],
  "blocker": "",
  "skip": false,
  "data": {}
}
```

#### `continue` and `skip` semantics

| Field value | Effect |
|---|---|
| `continue: true` or omitted (default) | Next step runs. |
| `continue: false` on a non-final step | Chain stops (`stop_reason: "stopped_by_handoff"`); remaining steps are `skipped_by_handoff`. |
| `continue: false` on the final step | Ignored with a warning. |
| `skip: true` | Step did no work (no-op); the chain continues. |

#### Payload limits and truncation

`data` is capped at `KLIM_HANDOFF_DATA_MAX_BYTES` (8192 bytes by default; accepted range `1024..65536`, out-of-range values fall back to 8192); `blocker` is capped at 300 bytes, and string lengths, key counts, and nesting depth are sanitized. When the previous handoff exceeds the 4096-byte inline context budget, `ChainHandoff.build_inline_handoff_json` structurally truncates it to still-valid JSON with `"data_truncated": true` and a `full_handoff_file` pointer to the full `handoff.json`. `best_effort` chains with no parsed handoff fall back to a truncated report excerpt.

#### Validation (`best_effort` vs `strict`)

`strict` validates only that a `klim-handoff` block parses as a JSON object and that, when configured, required `handoff_keys` and `handoff_data_keys` are present and non-blank; it does **not** validate arbitrary key values or types. Missing or invalid JSON in `strict` mode marks the step `invalid_output`. `best_effort` (default) falls back to a report excerpt when no valid handoff block is found.

#### Conventions

Put machine-readable ids/status and a short `data.blocker` string in `data` (or `blocker`), and a human-readable summary in `summary`; keep `blocker` short. Normal and no-op non-final steps always emit `continue: true` — "nothing to do" is not a stop. See the [chain authoring checklist](https://github.com/ozgurulukir/klim/blob/master/skills/klim/SKILL.md#chain-authoring-checklist).

#### Chain run artifacts and inspection

Klim stores per-step artifacts under `<data_dir>/chains/<chain_id>/runs/<chain_run_id>/step-NN-<job_id>/{input.json, handoff.json}`, a run summary in `manifest.json`, and a pointer in `<data_dir>/chains/<chain_id>/latest.json` (`chain_id`, `chain_run_id`, `updated_at`); these never touch target repositories.

| File | Key fields |
|---|---|
| `input.json` | `chain_id`, `chain_run_id`, `step_index`, `total_steps`, `job_id`, `prev_job_id`, `prev_status`, `prev_report_file`, `prev_handoff_file`, `prev_worktree_branch`, `prev_handoff` |
| `handoff.json` | `chain_id`, `chain_run_id`, `step_index`, `job_id`, `status`, `report_file`, `found`, `valid`, `error`, `blocker`, `data_truncated`, `data` |
| `manifest.json` | `chain_id`, `chain_name`, `chain_run_id`, `status`, `stop_reason`, `handoff_mode`, `stop_on_error`, `started_at`, `finished_at`, `duration_sec`, `budget_sec`, `budget_spent_sec`, `run_dir`, `steps`, optional `warnings`, `cleanup`, `cleaned_worktrees`, `cleaned_branches`, `cleanup_errors` |

`klim chains runs --json` returns recent manifests (newest first); each `manifest.steps` entry carries `step_index`, `job_id`, `run_id`, `status`, `duration_sec`, `exit_code`, `report_file`, `repo_dir`, `default_branch`, `base_commit`, `dirty_tree`, `worktree_branch`, `worktree_dir`, `input_file`, `handoff_file`, `handoff_valid`, `handoff_error`, `handoff`, `blocker`, `handoff_data_keys`, `handoff_data_truncated`, and optional `noop` / `child_pid`; skipped steps have `duration_sec: 0.0` and `null` artifact fields.

`stop_reason` in the manifest tells you why a chain stopped:

| `stop_reason` | Meaning and next action |
|---|---|
| `nil` | No stop; inspect individual step statuses. |
| `step_failed` | A step ended `error`/`timeout`/`skipped_locked` with `stop_on_error` on; read that step's report and `.err.log`. |
| `invalid_handoff` | Strict chain got an invalid/missing `klim-handoff` block; check `handoff_error` and the report tail. |
| `stopped_by_handoff` | A non-final step set `continue: false`; check `blocker` and `data` in its `handoff.json`. |
| `budget_exhausted` | `max_duration_sec` cannot fit the next step; raise the budget or narrow steps. |
| `interrupted` | SIGINT/SIGTERM aborted the run; inspect the `aborted` step and preserved worktree/branch. |
| `locked` | Per-chain lock or the global chain gate was held (`status: "skipped_locked"`); wait and retry. |

`status` values on the manifest or a step and their next action:

| `status` | Next action |
|---|---|
| `ok` | None; inspect step handoffs if needed. |
| `error` | Read the step report and `.err.log`, then fix and re-run. |
| `timeout` | Raise the step's `timeout_sec` or narrow its scope. |
| `aborted` | Interrupted; inspect the preserved worktree/branch and re-run. |
| `skipped_locked` | Wait for the active lock holder and retry. |
| `incomplete` | Run dir without `manifest.json`; `klim gc` removes it after a grace period. |
| `invalid_output` | Emit a valid `klim-handoff` block (or required keys in `strict` mode). |
| `skipped` | Expected after a budget stop or interrupt; check `stop_reason`. |
| `skipped_by_handoff` | Expected after a non-final `continue: false`; check `blocker`/`data`. |

**Dry-run caveat:** `klim chains run <CHAIN_ID> --dry-run --json` invokes no agent or script and creates no worktrees, but still writes a synthetic run directory with synthetic step reports whose handoffs contain `"data": {"dry_run": true}`, plus `manifest.json`, `latest.json`, and `history.jsonl` entries. Those runs appear in `klim chains runs` unless you inspect `dry_run` or clean them up.

Manifests always include `budget_sec` (configured `max_duration_sec`) and `budget_spent_sec` (same rounded value as `duration_sec`). An interrupt (SIGINT/SIGTERM) persists a manifest with `status: "aborted"` / `stop_reason: "interrupted"`, records the in-flight step as `aborted` (including preserved worktree, branch, and child PID), and writes an `interrupted` history row plus report. Run directories without a manifest surface as `status: "incomplete"` in `klim chains runs` and are removed by `klim gc` after a bounded grace period.

`klim chains run <CHAIN_ID> --cleanup[=success|always]` removes preserved worktrees under `<data_dir>/worktrees` and `klim/...` branches created by that run; bare `--cleanup` defaults to `success` (only when `status: "ok"` and `stop_reason` is null), while `always` also cleans failed or handoff-stopped runs (never an interrupted run). When requested, the manifest adds `cleanup` (mode), `cleaned_worktrees`, `cleaned_branches`, and `cleanup_errors` (sanitized; cleanup failures never change chain `status`). Without `--cleanup`, human output prints the exact `klim gc --dry-run` and `git branch -D <klim/...>` next-step hints when such artifacts exist (`--json` omits the hint).

Every chain run acquires `<data_dir>/locks/chains.lock` before its per-chain lock in `<data_dir>/locks/chains/<CHAIN_ID>.lock`: normal runs take `LOCK_SH` (allowing concurrent runs of distinct chains), while `klim chains run <CHAIN_ID> --exclusive` takes `LOCK_EX` so only one chain run proceeds at a time across all chain IDs. Exclusive contention raises a `ValidationError` (exit `2`) with a hint to wait or omit `--exclusive`; non-exclusive contention returns `status: "skipped_locked"` / `stop_reason: "locked"`. Scheduled chain commands never pass `--exclusive`, so `--exclusive` only affects opt-in manual runs (LOCK_EX vs LOCK_SH on `<data_dir>/locks/chains.lock`); prevent scheduled overlap by staggering cron schedules or using an external ordering runner, as stated in the `cron_overlap` lint hint. Job locks live separately under `<data_dir>/locks/jobs/<JOB_ID>.lock`. `klim locks` lists active and stale job/chain locks; `klim locks --prune` unlinks only unheld locks, claiming each lock exclusively on its verified inode before removal and reporting any skipped entries.

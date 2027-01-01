---
title: Configuration
description: Environment variables, script variables, fixed defaults, and OS user data directory layout.
category: Reference
order: 6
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
| `KLIM_DATA_DIR` | Linux: `$XDG_DATA_HOME/klim` (`~/.local/share/klim`), macOS: `~/Library/Application Support/klim`, Windows: `%LOCALAPPDATA%\klim` | Root directory for all runtime state. |
| `AUDIT_DATA_DIR` | Same as `KLIM_DATA_DIR` | Legacy alias for `KLIM_DATA_DIR`, used only when `KLIM_DATA_DIR` is unset or blank. |
| `KLIM_LANG` | `en` | Default locale (`en` or `tr`) for CLI messages and Web UI fallback. |
| `KLIM_UI_HOST` (alias: `AUDIT_UI_HOST`) | `127.0.0.1` | Bind host for `klim ui`. Blank/whitespace-only values are treated as unset: resolution falls through `KLIM_UI_HOST` → `AUDIT_UI_HOST` → default, and a blank `--host ""` likewise falls through to the env-resolved value. |
| `KLIM_UI_PORT` (alias: `AUDIT_UI_PORT`) | `4567` | Listen port for `klim ui`. Blank/whitespace-only values are treated as unset: resolution falls through `KLIM_UI_PORT` → `AUDIT_UI_PORT` → default, and a blank `--port ""` likewise falls through to the env-resolved value. |
| `AUDIT_DEFAULT_AGENT_TYPE` | `agy` | Default headless agent provider for new jobs. Unsupported values are rejected. |
| `AUDIT_DEFAULT_AGENT_BIN` (legacy alias: `AUDIT_DEFAULT_AGY_BIN`) | Provider default | Default agent CLI binary or path. **Trusted input only:** set it deliberately, never from untrusted or generated data. Accepted values are a bare executable name (`codex`) or a single absolute path under a trusted root (a `PATH` directory, the Klim data dir, or the Klim install dir). Values containing whitespace, embedded arguments, or paths outside those roots are rejected. A non-registry override is logged to stderr on use; it applies to the default agent type, while other providers keep their registry binary. The legacy alias is honoured when the primary variable is unset or blank. |
| `AUDIT_DRY_RUN` | `0` | When `1`, generates a safe no-op report without invoking external AI CLIs. For prompt jobs (including `worktree_write`/`worktree_autonomous`), guarantees are: no external agent is spawned, no worktree is created, and no repository inspection is performed — the report is a preview of the job configuration and explicitly says repository state/commit were not read. It never reports real-repo identifiers or git subprocess output. `inline`/`file` custom scripts are not executed under dry-run and receive the same synthetic report/handoff as prompt jobs, so side-effecting scripts are never executed; no runner opt-in is provided to execute them during dry-run. |
| `KLIM_NO_UPDATE_CHECK` | unset | When `1` (`true`/`yes`/`on`), disables RubyGems update checks and CLI/UI update notices. |
| `KLIM_INLINE_REPORT_MAX_BYTES` | `16384` | Caps inlined `context_report_path` report bodies appended to agent prompts; read by `Config` and inherited by custom scripts. Invalid/non-positive values fall back to the default. |
| `KLIM_HANDOFF_DATA_MAX_BYTES` | `8192` | Caps the `data` object of a chain `klim-handoff` envelope; accepts `1024..65536`, and invalid/out-of-range values fall back to the default. |
| `KLIM_DRAFT_TIMEOUT_SEC` | `120` | Timeout in seconds for read-only local-agent AI form drafting (`AgentDrafter`); accepts `1..86400`. Invalid/out-of-range values fall back to the default. |
| `KLIM_COMMIT_USER_NAME` / `KLIM_COMMIT_USER_EMAIL` | unset | Optional commit identity pin used ONLY for Klim's own finalize commit (leftover uncommitted changes at the end of a `worktree_write`/`worktree_autonomous` run in `WorktreeManager#finalize_changes!`). By default that commit uses the target repo's own git configuration (local > global `user.name`/`user.email`, or `GIT_AUTHOR_*`/`GIT_COMMITTER_*` env); Klim never substitutes its own author and never adds trailers. Set these only when scheduled runs must commit under a dedicated bot identity; each variable applies independently (blank values are ignored). |
| `KLIM_NO_COMMIT_TRAILERS` | unset | Opt-in (default off) prompt rule: when `1` (`true`/`yes`/`on`), the worktree agent prompt additionally forbids `Co-Authored-By:` / `Signed-off-by:` trailers and changing the repo commit identity. By default Klim says nothing about trailers or commit identity to agents, so an operator's own global agent instructions (e.g. a personal `AGENTS.md` requiring `Co-Authored-By:` trailers) keep applying. |
| `KLIM_FETCH_BEFORE_RUN` | unset (default: no fetch) | Opt-in security-adjacent knob: when `1`, worktree runs execute inert `git fetch --prune origin` before resolving the base ref, so `origin/<branch>` (including the default branch picked from `refs/remotes/origin/HEAD`) picks up upstream commits. Default is no fetch, so worktrees are cut from local refs only. Also available as `klim run --fetch` / `klim chains run --fetch`. Credential helpers and askpass are cleared for the fetch; failures record a failed run with remediation. |
| `KLIM_REQUIRE_CLEAN_REPO` | unset (default: warn only) | Opt-in security-adjacent knob: by default worktree runs only warn on a dirty working tree, a branch other than the default branch (`origin/HEAD` or local `HEAD`), or a detached HEAD / unknown branch where no reliable branch was detected and the worktree base may fall back to the default branch or `HEAD` unless a chain or `base_ref` override applies; when `1`, they refuse to start and persist an `error` run record with remediation instead of cutting a worktree (a clean detached HEAD is not an exception: check out the default branch or set `KLIM_REQUIRE_CLEAN_REPO=0`). Also available as `klim run --require-clean` / `klim chains run --require-clean`. Ignored in dry-run. |
| `KLIM_AUTOCOMMIT` | unset (default: enabled) | Opt-in security-adjacent knob: by default `WorktreeManager#finalize_changes!` runs `git add -A` and `git commit` for leftover changes (bypassing the target repo's hooks with `--no-verify` unless `KLIM_RUN_HOOKS=1`). When `0`, it skips that commit and preserves the dirty worktree and branch for inspection (`autocommit_skipped` in the report and history). Any commits made by the agent itself are still recorded. |
| `KLIM_RUN_HOOKS` | unset (default: off) | Opt-in security-adjacent knob: by default the finalize commit in worktree modes passes `--no-verify` and overrides `core.hooksPath` so repo hooks do not run; when `1`, those are omitted and the target repo's own hooks run. Inert env (filters/fsmonitor) and `commit.gpgsign=false` still apply. Use only on trusted repositories because this executes repo-local hook code. |

## Script environment variables (`inline` and `file` modes)

When executing a job with `source_type: "inline"` or `"file"`, `Runner` sets `cwd` to `repo_dir` and passes these environment variables (not needed for default `source_type: "prompt"` jobs):

| Variable | Source | Meaning |
|---|---|---|
| `AUDIT_JOB_ID` | `job["id"]` | Unique job ID |
| `AUDIT_JOB_NAME` | `job["name"]` | Display name |
| `AUDIT_REPO_DIR` | `job["repo_dir"]` | Absolute target repository path |
| `AUDIT_AGENT_TYPE` | `job["agent_type"]` | Configured provider (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) |
| `AUDIT_AGENT_BIN` | `job["agent_bin"]` | Agent CLI binary or path. On Windows, bare `.cmd`/`.bat` shims without a sibling `.ps1` fail closed with exit code `2` because `cmd.exe` cannot safely represent multi-line prompts; point to a sibling `.ps1`, a native `.exe`, or the underlying entrypoint. |
| `AUDIT_AGY_BIN` | `agent_bin` | Legacy alias carrying the same resolved agent binary/path as `AUDIT_AGENT_BIN`. |
| `AUDIT_AGENT_MODEL` | `job["agent_model"]` | Optional model identifier |
| `AUDIT_AGENT_ARGS` | `job["agent_args"]` | Optional extra CLI flags |
| `AUDIT_PROMPT` | `job["audit_prompt"]` | Task prompt text configured on the job |
| `KLIM_CHAIN_ID`, `KLIM_CHAIN_RUN_ID`, `KLIM_CHAIN_STEP_INDEX`, `KLIM_CHAIN_TOTAL_STEPS` | `ChainRunner` | Set only when a job executes as part of a chain |
| `KLIM_CHAIN_INPUT_FILE`, `KLIM_PREV_JOB_ID`, `KLIM_PREV_STATUS`, `KLIM_PREV_REPORT_FILE`, `KLIM_PREV_HANDOFF_FILE`, `KLIM_PREV_WORKTREE_BRANCH` | `ChainRunner` | Paths and metadata for the previous chain step's input/output artifacts (including `prev_worktree_branch` when the previous step committed changes in `worktree_write` mode) |
| `AUDIT_WORKSPACE_MODE`, `AUDIT_WORKTREE_DIR`, `AUDIT_WORKTREE_BRANCH`, `AUDIT_SOURCE_REPO_DIR` | `Runner` | Set during execution; worktree variables are populated in both `worktree_write` and `worktree_autonomous` modes |
| `AUDIT_BASE_REF` | `Runner` (`worktree[:base_ref]`) | Effective worktree base ref for script jobs in worktree modes (continued chain branch > previous step's worktree branch > `base_ref` > `HEAD`) |
| `KLIM_CHAIN_PROMPT_PREAMBLE` | `ChainRunner#build_chain_context` | Script env var carrying the expanded chain-level `prompt_preamble`, prepended to the prompt by the shipped runners (and prepended in Ruby for `prompt` jobs). Computed per step; not an operator-set variable. |
| `KLIM_CHAIN_PROMPT_SUFFIX` | `ChainRunner#build_chain_context` | Script env var computed per step (not operator-set): previous-step context (ids, status, report path, branch, structured handoff JSON or fallback report excerpt) + expanded chain-level `prompt_suffix` + `klim-handoff` output contract. Custom `inline`/`file` script jobs receive it as an env var and only use it if the script forwards it (as the shipped runners do); `prompt` jobs get the same text appended automatically in Ruby. |

**Cross-platform script execution (`Runner#resolve_script_command`):**

- On Linux/macOS: runs directly if executable, otherwise via `/bin/bash <script>`.
- On Windows: `.ps1` runs via `pwsh -NoProfile -File <script>`, `.bat`/`.cmd` via `cmd.exe /c <script>`, and `.sh` via `bash <script>`.

## Fixed defaults

Source: `lib/audit_manager/config.rb`

| Constant | Value | Purpose |
|---|---|---|
| `DEFAULT_TIMEOUT_SEC` | `300` | Default job timeout in seconds (range `1..86400`). |
| `DEFAULT_CRON_EXPR` | `0 2 * * *` | Schedule used when `cron_expr` is left empty, evaluated in the host's **local time zone** (not UTC; Klim does not set `TZ`/`CRON_TZ`, and DST shifts local runs). `klim schedule preview` shows the native crontab / `StartCalendarInterval` / `schtasks /ST HH:MM` schedule with no UTC conversion; see [Runbook](/docs/runbook/#cron-time-zone). |
| `DEFAULT_AGENT_TYPE` | `agy` | Provider used when `AUDIT_DEFAULT_AGENT_TYPE` is unset. |
| `DEFAULT_WORKSPACE_MODE` | `read_only` | Safe default; writes require explicit `worktree_write` or `worktree_autonomous`. |
| `DEFAULT_SOURCE_TYPE` | `prompt` | Default execution mode (direct Ruby invocation, no shell script). |
| `DEFAULT_HANDOFF_MODE` | `best_effort` | Chain fallback to report excerpt when handoff JSON is missing. |
| `DEFAULT_JOB_ENABLED` | `false` | Persisted jobs are paused unless explicitly enabled. |
| `DEFAULT_CHAIN_ENABLED` | `true` | Chains are active unless paused. |
| `DEFAULT_CHAIN_STOP_ON_ERROR` | `true` | Chains halt on a failed step unless configured to continue. |
| `DEFAULT_CHAIN_MAX_DURATION_SEC` | `0` | Default chain wall-clock budget in seconds (`0` = unlimited). |
| `MAX_CHAIN_DURATION_SEC` | `604800` | Maximum chain wall-clock budget (7 days). |
| `DEFAULT_INLINE_REPORT_MAX_BYTES` | `16384` | Default cap for inlined report context (`KLIM_INLINE_REPORT_MAX_BYTES`). |
| `DEFAULT_HANDOFF_DATA_MAX_BYTES` | `8192` | Default cap for chain handoff `data` (`KLIM_HANDOFF_DATA_MAX_BYTES`); accepted range `1024..65536`, out-of-range values fall back to 8192. |
| `DEFAULT_DRAFT_TIMEOUT_SEC` | `120` | Default timeout in seconds for read-only AI form drafting (`KLIM_DRAFT_TIMEOUT_SEC`). |

## Repo profile tokens (`<data_dir>/repos.json`)

Chain `prompt_preamble`, `prompt_suffix`, and job `audit_prompt` (`AUDIT_PROMPT` for script jobs) expand `{{token}}` placeholders against `{{chain_id}}`, `{{step_index}}`, `{{total_steps}}`, `{{job_id}}`, and the current step's `repos.json` profile tokens: `{{repo.gates}}`, `{{repo.base_ref}}`, `{{repo.default_branch}}`, `{{repo.gh_slug}}`, `{{repo.invariants}}`, and `{{repo.test_isolation}}`. Array tokens join with `"\n- "` and a leading `"- "` (empty when unset); unknown or missing tokens stay literal so existing prompts are unaffected. Profiles are keyed by canonical repo path and are optional — nothing is shipped by default.

## Data directory layout

All paths are defined in one place by `AuditManager::Platform.default_data_dir` and `AuditManager::Config`; `Config#bootstrap!` creates the directories and empty `jobs.json` on first run, while other files are written lazily when used:

| Path | Contents |
|---|---|
| `<data_dir>/jobs.json` | Configured job definitions |
| `<data_dir>/prompts.json` | Reusable prompt library |
| `<data_dir>/chains.json` | Linear job chain definitions |
| `<data_dir>/repos.json` | Per-repository profiles keyed by canonical repo path (`base_ref`, `default_branch`, `gh_slug`, `gates`, `invariants`, `test_isolation`) supplying `{{repo.*}}` chain prompt tokens |
| `<data_dir>/chains/<id>/latest.json` | Pointer to the latest `chain_run_id` (Windows-safe, no symlink required) |
| `<data_dir>/chains/<id>/runs/<run_id>/manifest.json` | Chain run summary and step statuses |
| `<data_dir>/chains/<id>/runs/<run_id>/step-NN-<job_id>/{input.json,handoff.json}` | Per-step input context and parsed `klim-handoff` JSON |
| `<data_dir>/worktrees/` | Ephemeral Git worktrees with short fixed-length directory names for `worktree_write` / `worktree_autonomous` jobs (automatically cleaned up after each run) |
| `<data_dir>/worktree_meta/<short-dir>.json` | Worktree manifest (`worktree_dir`, `job_id`, `branch`, `repo_dir`, `timestamp_tag`, `created_at`) used for lookup and stale-worktree GC |
| `<data_dir>/scripts/*.sh` (POSIX) / `*.ps1` (Windows) | Library scripts (`ScriptStore`) and legacy location migrated from by `inline` jobs |
| `<data_dir>/scripts/inline/<job_id>.sh` (POSIX) / `.ps1` (Windows) | Saved `inline` job scripts (extension from `Config.default_script_ext`) |
| `<data_dir>/reports/audit-<id>-YYYYMMDD-HHMMSS.md` | Timestamped Markdown reports |
| `<data_dir>/reports/audit-<id>-YYYYMMDD-HHMMSS.err.log` | Captured `stderr` (written only when non-empty) |
| `<data_dir>/reports/latest-<id>.md` | Symlink (or copy fallback on Windows) to latest report |
| `<data_dir>/locks/jobs/<job_id>.lock` | Per-job non-blocking `flock` (`LOCK_EX \| LOCK_NB`) run lock |
| `<data_dir>/locks/chains/<chain_id>.lock` | Per-chain non-blocking `flock` run lock |
| `<data_dir>/locks/chains.lock` | Global non-blocking `flock` held as `LOCK_SH` by every chain run and `LOCK_EX` by `klim chains run --exclusive` to serialize chain runs across all chain IDs |
| `<data_dir>/locks/_worktree_gc.lock` | Exclusive lock serializing `klim gc` runs |
| `klim locks` / `klim locks --prune` | Inspects `<data_dir>/locks/jobs/` and `<data_dir>/locks/chains/` for active and stale `<job_id>.lock` / `<chain_id>.lock` files; `--prune` removes only unheld locks while holding `LOCK_EX \| LOCK_NB` on the verified inode and reports skipped entries |
| `<data_dir>/locks/_jobs_store.lock`, `_prompts_store.lock`, `chains.json.lock`, `repos.json.lock`, `_history_store.lock`, `_scripts_store.lock`, `_bootstrap.lock` | Internal store locks serializing atomic JSON writes and first-run bootstrap |
| `<data_dir>/logs/ui-spawn.log`, `cron.log` | Background UI and scheduled execution logs |
| `<data_dir>/history.jsonl` | Append-only run history log |
| `<data_dir>/update_check.json` | 24-hour cached RubyGems latest-version check |

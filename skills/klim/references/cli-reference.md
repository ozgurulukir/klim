# Klim CLI Reference

`chain` is an alias for `chains`, and `cron` is an alias for `schedule`.

## Commands

| Command | Flags | Output |
|---|---|---|
| `klim run [JOB_ID]` | `--all`, `--dry-run`, `--fetch`, `--require-clean`, `--json` | NDJSON run records with `--json` (one compact JSON object per line; empty stdout when no results), table otherwise |
| `klim status` | `--json` | Version, data dir, enabled/total jobs, run summary, `active_runs` |
| `klim locks` | `--json`, `--prune` | Active and stale job/chain lock files (`{"active":[...],"stale":[...]}` with `--json`; `--prune` removes only unheld locks and adds `pruned` count) |
| `klim doctor` | `--json`, `--no-update-check` | OS, Ruby, data dir writability, Git, scheduler, installed agents |
| `klim jobs list` | `--json` | Configured jobs |
| `klim jobs show <id>` | `--json` | Single job definition |
| `klim jobs create` | `--id`, `--name`, `--repo`, `--agent`, `--bin`, `--model`, `--args`, `--source`, `--workspace`, `--base-ref`, `--script`, `--inline-file`, `--prompt`, `--context-report`, `--prompt-id`, `--cron`, `--timeout`, `--report-dir`, `--disabled`, `--json` | Created job (`--workspace`: `read_only` [default], `worktree_write`, or `worktree_autonomous`; `--base-ref`: worktree base ref such as `origin/main`, empty means `HEAD`) |
| `klim jobs update <id>` | `--name`, `--repo`, `--agent`, `--bin`, `--model`, `--args`, `--source`, `--workspace`, `--base-ref`, `--script`, `--inline-file`, `--prompt`, `--context-report`, `--prompt-id`, `--cron`, `--timeout`, `--report-dir`, `--disabled`, `--enabled`, `--confirm-workspace-mode`, `--dry-run`, `--json` | Updated job; only passed flags change (`--workspace`: `read_only`, `worktree_write`, or `worktree_autonomous`; escalation needs `--confirm-workspace-mode`; `--base-ref ""` clears the worktree base back to `HEAD`) |
| `klim jobs enable\|disable\|delete <id>` | `--json` | JSON job record (enable/disable) or `{"deleted":true,"job_id":...}` (delete) with `--json`; confirmation line otherwise |
| `klim chains list\|show\|create` | `--id`, `--name`, `--description`, `--steps`, `--cron`, `--handoff`, `--max-duration`, `--preamble-file`, `--suffix-file`, `--continue-on-error`, `--disabled`, `--strict`, `--json` | Chain definitions (`--strict` refuses to save on lint errors) |
| `klim chains update <id>` | `--name`, `--description`, `--steps`, `--cron`, `--handoff`, `--max-duration`, `--preamble-file`, `--suffix-file`, `--stop-on-error`, `--continue-on-error`, `--disabled`, `--enabled`, `--strict`, `--dry-run`, `--json` | Updated chain definition; historical run manifests are untouched (`--strict` refuses to save on lint errors) |
| `klim chains delete\|enable\|disable <id>` | `--json` | JSON chain record (enable/disable) or `{"deleted":true,"chain_id":...}` (delete) with `--json`; confirmation line otherwise |
| `klim chains run <id>` | `--dry-run`, `--exclusive`, `--fetch`, `--require-clean`, `--cleanup[=success\|always]`, `--json` | Chain `manifest.json` with per-step statuses, parsed handoffs, `budget_sec`/`budget_spent_sec`, and optional cleanup results (`--exclusive` holds `<data_dir>/locks/chains.lock`) |
| `klim chains runs <id>` | `--limit`, `--json` | Recent chain run manifests (`[]` with exit `1` when no runs are recorded) |
| `klim chains validate <id\|--file PATH>` | `--check-refs`, `--json` | Read-only lint findings (`errors`, `warnings`, `ok`); exit `1` when errors exist, `2` on usage/structural errors |
| `klim prompts list\|show\|create` | `--id`, `--title`, `--description`, `--content`, `--file`, `--json` | Prompt records |
| `klim prompts update <id>` | `--title`, `--description`, `--content`, `--file`, `--dry-run`, `--json` | Updated prompt record; only passed flags change |
| `klim prompts delete <id>` | `--json` | `{"deleted":true,"prompt_id":...}` with `--json`; confirmation line otherwise |
| `klim agents` | `--json` | Supported providers (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) and `PATH` status |
| `klim history` | `--job`, `--status`, `--limit`, `--json` | Filtered `history.jsonl` entries |
| `klim reports [JOB_ID]` | `--path` | Latest Markdown report body or resolved file path |
| `klim schedule <preview\|install\|remove\|status>` | — | OS-native user scheduler (`crontab`, `launchd`, `schtasks`) |
| `klim gc` | `--dry-run`, `--json` | GC summary (`removed`, `removed_no_hooks`, `removed_manifests`, `skipped_active`, `skipped_active_no_hooks`, `skipped_unknown`, `skipped_unsafe`, `skipped_unsafe_no_hooks`, `pruned_repos`, `failed`, `failed_no_hooks`) |
| `klim ui` | `--host`, `--port` | Starts local Web UI (default `127.0.0.1:4567`) |
| `klim completion <bash\|zsh\|fish\|pwsh>` | — | Shell completion script |
| `klim version` | `--check`, `--json` | Version string; with `--check`, RubyGems update-check result |

Update `--dry-run` validates the merged record exactly like a real save: invalid values exit `2` with nothing printed or written, while valid previews print the raw merged record and write nothing.

## Custom Script Contract (`--source inline` / `--source file`)

Scripts are only needed for custom pre/post processing, conditional logic, or non-agent checks; default `--source prompt` invokes the agent directly in Ruby.

- **Working directory:** `repo_dir`
- **Outputs:** `stdout` is saved as the Markdown report; non-empty `stderr` is saved to `.err.log`; exit code `0` marks the run `ok`.
- **Environment variables:** `AUDIT_JOB_ID`, `AUDIT_JOB_NAME`, `AUDIT_REPO_DIR`, `AUDIT_WORKSPACE_MODE`, `AUDIT_AGENT_TYPE`, `AUDIT_AGENT_BIN`, `AUDIT_AGENT_MODEL`, `AUDIT_AGENT_ARGS`, `AUDIT_PROMPT` (plus `AUDIT_BASE_REF`, `AUDIT_WORKTREE_DIR`, `AUDIT_WORKTREE_BRANCH`, `AUDIT_SOURCE_REPO_DIR` in `worktree_write` and `worktree_autonomous` modes). When running inside a chain, Klim also sets `KLIM_CHAIN_ID`, `KLIM_CHAIN_RUN_ID`, `KLIM_CHAIN_STEP_INDEX`, `KLIM_CHAIN_TOTAL_STEPS`, `KLIM_CHAIN_INPUT_FILE`, `KLIM_PREV_JOB_ID`, `KLIM_PREV_STATUS`, `KLIM_PREV_REPORT_FILE`, `KLIM_PREV_HANDOFF_FILE`, and `KLIM_PREV_WORKTREE_BRANCH`.
- **Cross-platform dispatch:** On Windows, `.ps1` runs via `pwsh -NoProfile -File`, `.bat`/`.cmd` via `cmd.exe /c`, and `.sh` via `bash`.

## Environment Variables

- `KLIM_DATA_DIR`: Override user data directory.
- `AUDIT_DATA_DIR`: Legacy alias for `KLIM_DATA_DIR`, used only when `KLIM_DATA_DIR` is unset or blank.
- `KLIM_NO_UPDATE_CHECK=1`: Disable RubyGems update checks and CLI/UI update notices (also `klim doctor --no-update-check`).
- `KLIM_LANG`: `en` (default) or `tr`.
- `KLIM_UI_HOST` / `KLIM_UI_PORT` (legacy aliases: `AUDIT_UI_HOST`, `AUDIT_UI_PORT`): Bind host (`127.0.0.1`) and port (`4567`) for `klim ui`.
- `AUDIT_DEFAULT_AGENT_TYPE`: Default headless agent provider for new jobs (`agy` by default; unsupported values are rejected).
- `AUDIT_DEFAULT_AGENT_BIN` (legacy alias: `AUDIT_DEFAULT_AGY_BIN`): Default agent CLI binary or path (trusted input only; bare executable name or absolute path under `PATH`, the Klim data dir, or the Klim install dir). The legacy alias is honoured when the primary variable is unset or blank.
- `AUDIT_DRY_RUN=1`: Skip external agent execution and do not execute custom `--source inline`/`--source file` scripts, emitting a synthetic dry-run Markdown report (and a `klim-handoff` JSON block for chain steps). No runner opt-in is provided to execute custom scripts during dry-run.
- `KLIM_INLINE_REPORT_MAX_BYTES`: Cap inlined `context_report_path` report bodies appended to agent prompts (default `16384`).
- `KLIM_DRAFT_TIMEOUT_SEC`: Timeout in seconds for read-only local-agent AI form drafting (default `120`, range `1..86400`).
- `KLIM_COMMIT_USER_NAME` / `KLIM_COMMIT_USER_EMAIL`: Optional commit identity pin used only for Klim's own finalize commit in worktree modes (blank values ignored; by default the target repo's git config applies).
- `KLIM_NO_COMMIT_TRAILERS=1`: Opt-in prompt rule forbidding `Co-Authored-By:` / `Signed-off-by:` trailers and commit identity changes in worktree agent prompts.
- `KLIM_FETCH_BEFORE_RUN=1`: Opt-in inert `git fetch --prune origin` before worktree base-ref resolution (also `--fetch` on `klim run` and `klim chains run`).
- `KLIM_REQUIRE_CLEAN_REPO=1`: Opt-in refusal of worktree runs on a dirty tree, a branch other than the default branch, or a detached HEAD / unknown branch (also `--require-clean` on `klim run` and `klim chains run`).
- `KLIM_AUTOCOMMIT=0`: Skip `git add -A` / `git commit` for leftover worktree changes and preserve the dirty worktree and branch for inspection.
- `KLIM_RUN_HOOKS=1`: Allow the target repo's own hooks on the finalize commit (omits `--no-verify` and the `core.hooksPath` override); trusted repositories only.
- `KLIM_CHAIN_PROMPT_PREAMBLE` / `KLIM_CHAIN_PROMPT_SUFFIX`: Computed per step by `ChainRunner#build_chain_context`, not operator-set variables. `prompt_preamble` carries the expanded chain-level `prompt_preamble`; `prompt_suffix` carries previous-step context (ids, status, report path, branch, structured handoff JSON or fallback report excerpt) + the expanded chain-level `prompt_suffix` + the `klim-handoff` output contract. Custom `inline`/`file` script jobs receive them as env vars and only use them if the script forwards them (as the shipped runners do); `prompt` jobs get the text prepended/appended automatically in Ruby. `KLIM_CHAIN_STEP_INDEX` and `KLIM_CHAIN_TOTAL_STEPS` are likewise computed per step for script jobs.

Chain prompt tokens: `prompt_preamble`, `prompt_suffix` (`--preamble-file` / `--suffix-file`), and job prompts expand `{{chain_id}}`, `{{step_index}}`, `{{total_steps}}`, `{{job_id}}`, and `{{repo.*}}` values from optional `<data_dir>/repos.json` profiles (`{{repo.gates}}`, `{{repo.base_ref}}`, `{{repo.default_branch}}`, `{{repo.gh_slug}}`, `{{repo.invariants}}`, `{{repo.test_isolation}}`). Unknown tokens stay literal. Security-adjacent defaults: `KLIM_AUTOCOMMIT` is on (finalize commit bypasses repo hooks with `--no-verify` unless `KLIM_RUN_HOOKS=1`), `KLIM_RUN_HOOKS=1` is off, `KLIM_REQUIRE_CLEAN_REPO=1` is off (default warn only), and `KLIM_FETCH_BEFORE_RUN=1` is off (default no fetch). `--max-duration <sec>` caps a chain's wall-clock budget (0 = unlimited); exceeding it stops with `stop_reason: "budget_exhausted"`.

## Exit Codes

- `0`: Success (`ok` or `skipped_locked`).
- `1`: One or more jobs ended in `error` or `timeout`, a chain run ended in `error` or `timeout`, scheduler command failed, `klim doctor` found the data dir unwritable, `klim gc` failed to remove a stale worktree or orphan hooks dir, `klim chains runs <id>` found no recorded runs for an existing chain, or `klim chains validate` found error findings.
- `2`: Invalid CLI syntax, unknown command, unsupported shell, or `ValidationError` (including `chains create/update --strict` lint failures and `chains run --exclusive` lock contention).

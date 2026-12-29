---
name: klim
description: Operates the Klim headless CLI (`klim`) to create, update, chain, schedule, run, and inspect multi-repo coding-agent jobs, linear job chains (`klim-handoff`), reusable prompts, run history, and Markdown reports across Linux, macOS, and Windows. Use when the user asks to automate repo audits, chain multiple agents (e.g., 2nd opinion / audit-to-action), edit a saved job, chain, or prompt in place, schedule coding agents (agy, claude, codex, opencode, gemini, custom), run `klim` headless commands, inspect job reports, clean up stale worktrees, or diagnose Klim setup.
license: MIT
compatibility: Requires Ruby >= 3.2 and the `klim` gem (`gem install klim`).
metadata:
  author: ozgurulukir
  version: "0.13.0"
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
- Klim appends a compact output contract to chained steps asking the agent to finish its Markdown report with a fenced ```` ```json klim-handoff ```` block (`continue`, `severity`, `summary`, `next_focus`, `blocker`, `skip`, `data`).
- Klim parses the block and writes `<data_dir>/chains/<chain_id>/runs/<run_id>/step-NN-<job_id>/{input.json, handoff.json}` plus `manifest.json` and `latest.json` (never touching target repos).

`continue` semantics for non-final steps:

| Handoff value | Effect |
|---|---|
| `true` or omitted (default) | Run the next step. |
| `false` (non-final step) | **Stop the chain** (`stop_reason: "stopped_by_handoff"`); remaining steps are `skipped_by_handoff`. |
| `false` (final step) | Ignored with a warning; there is no next step. |
| `"skip": true` | Step did no work (no-op); the chain continues. |

Plain rule: normal and no-op non-final steps always emit `continue: true`. "Ready to merge", "nothing to do", and "already done" belong in `summary`, `next_focus`, or `data` — never in `continue`. Reserve `continue: false` for a genuine blocker such as an unmet prerequisite or a red required check, with a short `blocker`. After a stop, look at `stop_reason` in `manifest.json` (see [Inspect a chain run](#inspect-a-chain-run) and [API and data contracts](../../docs/api-and-data-contracts.md#structured-handoff-envelope-klim-handoff)).

- **Worktree branch flow:** On the same repo, `worktree_write` bases new branches on the latest chain branch (local-only, never pushes). `worktree_autonomous` (use ONLY when the user explicitly requests push/PR/merge automation) **reuses the exact same `klim/...` branch** across consecutive steps so follow-up fixes update the same PR; intermediate `read_only` steps receive `KLIM_PREV_WORKTREE_BRANCH`. `--mode` is rejected in `agent_args` as a sandbox/approval override; Klim automatically appends `--mode accept-edits` for `agy` in `worktree_write`/`worktree_autonomous` modes. For autonomous shell commands (`git push`, `gh pr`), grant shell permissions in the agent's own CLI/settings rather than `agent_args`.

### Chain authoring checklist

Copy these checks into a prompt template when designing a chain:

1. **Prerequisite gate:** Start with a forge CLI check that depended-on issues/PRs are closed; when a prerequisite is unmet, stop with a `klim-handoff` block carrying `continue: false` and a short `blocker` instead of doing partial work.
2. **Base freshness:** Run `git fetch origin <base>` and rebase or fast-forward before starting. Klim cuts worktrees from local refs and only fetches with `--fetch` / `KLIM_FETCH_BEFORE_RUN=1`; name the repo's real default branch (for example `main`, not a placeholder).
3. **Repository gates:** Take test and lint commands from the repo's own `AGENTS.md` / `CONTRIBUTING.md` and put them in the step prompt or chain `--suffix-file`.
4. **CI self-check:** After pushing, read the forge's check status; if a required check failed, read its failing log and fix it on the same branch before ending the step.
5. **Structured output:** Put machine-readable ids/status and a short blocker in `data` (or `blocker`), and a human-readable summary in `summary`; keep `blocker` short.
6. **Safe defaults:** Use `--disabled` for manually-triggered chains, `klim chains run <id> --dry-run` first, and `klim chains validate <id>` plus `--strict` on create/update.

### Chain recipes

Pattern knowledge lives in prose and step lists, not importable JSON assets: the repo and built gem ship NO prompt library and NO example chain/job JSON (`data/` stays gitignored and excluded from `klim.gemspec`; see [CONTRIBUTING.md](../../CONTRIBUTING.md)). Author your own jobs and prompts; use placeholders only (`<data_dir>`, `<org>/<repo>`, `<base>`, `<chain_id>`), never personal prompts, paths, or account-specific identifiers. Full walkthroughs are in [Chain patterns](../../docs/chain-patterns.md).

**Per-issue wave** — one chain per issue, ordered by prerequisites by an external runner (a script, cron job, or scheduler outside Klim, because chains are linear):

1. Implement step: resolves the issue on an isolated branch, runs the repo's gates, pushes, and opens a draft PR; handoff carries the issue id, PR number, branch, and check status in `data`.
2. Read-only review step: reviews the PR diff and reports findings in `data` and `summary`.
3. Fix step: continues on the same `klim/...` branch, pushes fixes, and re-reads CI status.
4. Merge step: verifies required checks itself and merges only when green.

**Repository sweep** — one chain over the whole queue:

1. Solve issues: produce one PR per issue, stacking PRs when files overlap.
2. Review opened PRs: verify each PR and record its status and blockers in `data`.
3. Merge in dependency order and sync base: never merge a dependent before its prerequisite; after merging a prerequisite, retarget and rebase the dependent, re-run checks, then merge.

| Step role | Workspace mode | Handoff fields produced / consumed |
|---|---|---|
| Implement / fix / push | `worktree_autonomous` | Produces issue/PR ids, branch, check status in `data`; consumes `next_focus` and `data` ids |
| Review / verify | `read_only` | Produces findings and a short `blocker` in `data`; consumes ids, report path, branch |
| Merge gate | `worktree_autonomous` | Consumes ids and its own fresh check-status read; produces merged state in `data` |

Ordering and stop conditions: never merge a dependent before its prerequisite; after merging a prerequisite, retarget and rebase the dependent, re-run checks, then merge. Stop with `continue: false` and a short `blocker` when a required check is red or a blocker appears in `data`/`blocker`; otherwise emit `continue: true`. Use `worktree_autonomous` for steps that push, and `read_only` only when a step is truly read-only.

### Inspect a chain run

Per-step artifacts live under `<data_dir>/chains/<chain_id>/runs/<run_id>/step-NN-<job_id>/{input.json,handoff.json}`, with the run summary in `manifest.json` and a pointer in `<data_dir>/chains/<chain_id>/latest.json`. These files stay in the user data dir and never touch target repositories.

| File | Key fields |
|---|---|
| `input.json` | `chain_id`, `chain_run_id`, `step_index`, `total_steps`, `job_id`, `prev_job_id`, `prev_status`, `prev_report_file`, `prev_handoff_file`, `prev_worktree_branch`, `prev_handoff` |
| `handoff.json` | `chain_id`, `chain_run_id`, `step_index`, `job_id`, `status`, `report_file`, `found`, `valid`, `error`, `blocker`, `data_truncated`, `data` |
| `manifest.json` | `chain_id`, `chain_name`, `chain_run_id`, `status`, `stop_reason`, `handoff_mode`, `stop_on_error`, `started_at`, `finished_at`, `duration_sec`, `budget_sec`, `budget_spent_sec`, `run_dir`, `steps`, optional `warnings`, `cleanup`, `cleaned_worktrees`, `cleaned_branches`, `cleanup_errors` |
| `latest.json` | `chain_id`, `chain_run_id`, `updated_at` |

Each `manifest.steps` entry (also returned by `klim chains runs --json`) carries `step_index`, `job_id`, `run_id`, `status`, `duration_sec`, `exit_code`, `report_file`, `repo_dir`, `default_branch`, `base_commit`, `dirty_tree`, `worktree_branch`, `worktree_dir`, `input_file`, `handoff_file`, `handoff_valid`, `handoff_error`, `handoff`, `blocker`, `handoff_data_keys`, `handoff_data_truncated`, and optional `noop` / `child_pid`; skipped steps have `duration_sec: 0.0` and `null` artifact fields.

`stop_reason` in the manifest tells you why a chain stopped:

| `stop_reason` | Meaning and next action |
|---|---|
| `nil` | No stop; inspect individual step statuses. |
| `step_failed` | A step ended `error`/`timeout`/`skipped_locked` with `stop_on_error` on; read that step's report and `.err.log`. |
| `invalid_handoff` | Strict chain got an invalid/missing `klim-handoff` block; check `handoff_error` and the report tail. |
| `stopped_by_handoff` | A non-final step set `continue: false`; check `blocker` and `data` in its `handoff.json`. |
| `budget_exhausted` | `max_duration_sec` cannot fit the next step; raise the budget or narrow steps. |
| `interrupted` | SIGINT/SIGTERM aborted the run; inspect the `aborted` step and preserved worktree/branch. |
| `locked` | Per-chain lock was held (`status: "skipped_locked"`); wait and retry. |

`status` values on the manifest or a step: `ok` (done), `error` / `timeout` (read report and `.err.log`, then fix or raise `timeout_sec`), `aborted` (interrupted; inspect preserved worktree/branch), `skipped_locked` (wait for lock holder), `incomplete` (run dir without `manifest.json`, removed by `klim gc` after a grace period), `invalid_output` (emit a valid handoff block), `skipped` (check `stop_reason`), and `skipped_by_handoff` (expected after a handoff stop; check `blocker`/`data`). Full schemas and next actions are in [API and data contracts](../../docs/api-and-data-contracts.md).

**Dry-run caveat:** `klim chains run <id> --dry-run --json` invokes no agent or script and creates no worktrees, but still writes a synthetic run directory with synthetic step reports whose handoffs contain `"data": {"dry_run": true}`, plus `manifest.json`, `latest.json`, and `history.jsonl` entries. Those runs appear in `klim chains runs` unless you inspect `dry_run` or clean them up.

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
- **Gate PR merges on real checks:** A chain that ends in `gh pr merge` must either run behind branch protection with required checks, or contain a step that reads the forge's check status itself and refuses to merge while a required check is pending or failed. `--admin` / forcing a merge is never a valid chain behaviour. The step that opens the PR ends with a check-status read; if a required check failed, it reads the failing log and fixes it on the same branch before handing over. See [Use cases](../../docs/use-cases.md#autonomous-pr-lifecycle-worktree_autonomous) and [Chain patterns](../../docs/chain-patterns.md).

For full option flags, environment variables, and JSON schemas, read [references/cli-reference.md](references/cli-reference.md).

---
title: Runbook
description: Diagnostics, OS-native scheduler management, troubleshooting, interrupt behavior, and agent trust permissions.
category: Operations
order: 6
lang: en
kind: doc
source_doc: docs/runbook.md
---
# Runbook

## Diagnostics

Run `klim doctor` first whenever setting up a new machine or troubleshooting:

```bash
klim doctor
klim doctor --json
```

It checks OS/platform, Ruby version, writable data directory, Git binary, native scheduler backend, and installed headless agents.

## Managing user-level schedules

Klim uses your OS's native user-level scheduler without root privileges:

- **Linux:** User `crontab` (`# BEGIN KLIM MANAGED BLOCK`)
- **macOS:** `~/Library/LaunchAgents/io.klim.<job_id>.plist` (`launchctl`)
- **Windows:** Windows Task Scheduler (`\Klim\klim-job-<job_id>` and `\Klim\klim-chain-<chain_id>` via `schtasks.exe`)

```bash
klim schedule preview
klim schedule install
klim schedule status
klim schedule remove
```

## Troubleshooting

- **Job exits with `skipped_locked`:** Another run for the same `job_id` holds `<data_dir>/locks/<job_id>.lock`. Wait for it to finish or inspect running processes.
- **Job exits with `timeout`:** Raise `timeout_sec` (default `300`) with `klim jobs update <job_id> --timeout <sec>` (preview with `--dry-run --json` first) or via the edit form in `klim ui`.
- **Agent binary not found (`exit_code: 127`):** Run `klim agents` to inspect `PATH` resolution, or set `--bin /full/path/to/agent` on the job.
- **Windows bare `.cmd`/`.bat` agent fails (`exit_code: 2`):** Bare `.cmd`/`.bat` shims without a sibling `.ps1` fail closed because `cmd.exe` cannot safely represent multi-line prompts. Point `AUDIT_AGENT_BIN` (or `--bin`) at a sibling `.ps1` shim, a native `.exe`, or the underlying entrypoint directly.
- **Inspect stderr output:** Check `<data_dir>/reports/audit-<id>-<timestamp>.err.log` or open the `stderr` link in `klim ui`.
- **Stale worktree directories:** Preview with `klim gc --dry-run` and remove with `klim gc`. Active job/chain locks and committed `klim/...` branches are preserved. Manifest-less chain run directories older than 5 minutes are also swept.
- **`fatal: this operation must be run in a work tree`:** The target repository has `core.bare=true`. Fix an accidental flag with `git config --local core.bare false` (or point `repo_dir` at a non-bare checkout).

## Interrupt behavior

A single `SIGINT`/`SIGTERM` during a job or chain step terminates the child process group, persists an `interrupted` report and history row, and writes an `aborted` chain manifest (`stop_reason: "interrupted"`). If a signal arrives after Runner commits its report and history row, the completed step keeps its real status while remaining steps are marked `skipped`.

## Headless agent external directory & trust permissions

Follow-up jobs and chained runs sometimes ask a headless agent to read a prior report stored under `<data_dir>/reports/` (outside the target repository). Because headless runs have no interactive approval prompt, sandboxed agents may auto-reject the read.

Grant **least-privilege** access only to your Klim reports directory:

| Agent | CLI flag (`Extra CLI Args` / `--args`) | Persistent config / env |
|---|---|---|
| `agy` | *(none — use config)* | `--settings <json-or-file>` (session-only; allow reads of `<reports_dir>`, outside `agent_args`) |
| `claude` | *(none — use config)* | `permissions.additionalDirectories` in `~/.claude/settings.json` |
| `opencode` | *(configured in `opencode.json`)* | Allow `external_directory` for `<reports_dir>/*` (keep `edit` denied) in `~/.config/opencode/opencode.json` |
| `gemini` | `--include-directories <reports_dir>` | `GEMINI_CLI_TRUST_WORKSPACE=true` or `~/.gemini/trustedFolders.json` |
| `codex` | *(none — use config)* | Codex sandbox/profile config |

> [!IMPORTANT]
> Klim rejects directory-override flags (`--add-dir`, `--dir`, `-C`, `--cd`, `--cwd`, `--workdir`, `--project-dir`) and permission/config-override flags (`--settings`, `--allowedTools`, `--permission-mode`, `--approval-mode`, `--mode`, `--full-auto`, `--no-sandbox`) in `agent_args`. In `read_only` mode Klim also pins each agent's read-only behavior (`codex -s read-only`, `claude --permission-mode dontAsk`, `gemini --approval-mode default`, and for `agy` `--settings` denying `write_file(*)`).

> [!NOTE]
> Agent CLI flags and permission names change frequently across releases. Always verify the exact syntax against `<agent> --help` and each agent's current official documentation.

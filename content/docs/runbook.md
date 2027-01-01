---
title: Runbook
description: Diagnostics, OS-native scheduler management, troubleshooting, interrupt behavior, and agent trust permissions.
category: Operations
order: 7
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

### Cron time zone

Cron expressions are evaluated in the **host's local time zone**, not UTC: user `crontab`, macOS launchd `StartCalendarInterval`, and Windows Task Scheduler `/ST` all default to local system time, and Klim does not set `TZ` or `CRON_TZ` or perform UTC conversion. Daylight saving time shifts local runs.

Platform caveats: a `CRON_TZ` / `TZ` line placed above the managed block in the user crontab survives `klim schedule install` (and affects the whole user crontab); macOS launchd plists have no time-zone key; Windows `schtasks /Create ... /ST HH:MM` uses local machine time.

`klim schedule preview` renders the exact native schedule (for `0 2 * * *`, local 02:00 with no UTC conversion):

```text
# Linux (user crontab)
# BEGIN KLIM MANAGED BLOCK
0 2 * * * '<data_dir>/cron-run.sh' 'run' 'nightly-audit' >> '<data_dir>/logs/cron.log' 2>&1
# END KLIM MANAGED BLOCK

# macOS (launchd plist)
<key>StartCalendarInterval</key>
<dict>
      <key>Minute</key>
      <integer>0</integer>
      <key>Hour</key>
      <integer>2</integer>
</dict>

# Windows (Task Scheduler)
schtasks /Create /F /TN '\Klim\klim-job-nightly-audit' /TR '<data_dir>\...\cron-run.cmd' /SC DAILY /ST 02:00
```

## Troubleshooting

- **Job exits with `skipped_locked`:** Another run for the same `job_id` holds `<data_dir>/locks/jobs/<job_id>.lock`. Wait for it to finish or inspect running processes.
- **Inspecting or cleaning stale run locks:** Run `klim locks` (or `klim locks --json`) to list active and stale `<job_id>.lock` / `<chain_id>.lock` files under `<data_dir>/locks/jobs/` and `<data_dir>/locks/chains/`; `klim status` also reports `Active Runs: N` (and `active_runs` with `--json`). A lock left behind by a hard kill is unheld and shows under `Stale Locks`; `klim locks --prune` removes only those unheld locks after claiming `LOCK_EX | LOCK_NB` on the verified inode, so active or unreadable/unknown locks are never deleted (unprunable entries are reported as skipped). Internal `_*.lock`, `chains.lock`, `chains.json.lock`, `repos.json.lock`, and `log-*.lock` files are ignored.
- **Chain run refuses `--exclusive`:** `klim chains run <id> --exclusive` holds `<data_dir>/locks/chains.lock` with `LOCK_EX` before the per-chain lock; normal runs hold it with `LOCK_SH` and return `skipped_locked` on contention. If another chain run holds the global gate, `--exclusive` exits `2` with a hint to wait or omit `--exclusive`. Use `klim chains validate <id>` (or `--file <candidate.json> [--check-refs]`, `--strict` on create/update) to catch read-only write instructions, missing PR writers, strict handoff gaps, disabled jobs, cron overlap, and unresolvable `base_ref` values before running. Scheduled chain commands do not pass `--exclusive`, so the `cron_overlap` hint recommends staggering cron schedules or using an external ordering runner rather than passing `--exclusive`.
- **Job exits with `timeout`:** Raise the job's `timeout_sec` (default `300` seconds) with `klim jobs update <job_id> --timeout <sec>` (preview with `--dry-run --json` first) or the job's edit form in `klim ui`, or narrow the prompt scope.
- **Agent binary not found (`exit_code: 127`):** Run `klim agents` to inspect `PATH` resolution, or set `--bin /full/path/to/agent` on the job.
- **Windows bare `.cmd`/`.bat` agent fails (`exit_code: 2`):** Bare `.cmd`/`.bat` shims without a sibling `.ps1` fail closed because `cmd.exe` cannot safely represent multi-line prompts or characters such as newlines, quotes, `%`, and `!`. Point `AUDIT_AGENT_BIN` (or `--bin`) at a sibling `.ps1` shim (npm/pnpm install one next to the `.cmd`), a native `.exe`, or the underlying entrypoint directly.
- **Inspect stderr output:** Check `<data_dir>/reports/audit-<id>-<timestamp>.err.log` or open the `stderr` link in `klim ui` (failed worktree finalize commits preserve the full untruncated git output here).
- **Stale worktree directories:** Interrupted runs can leave ephemeral directories under `<data_dir>/worktrees/`. Run `klim gc --dry-run` to preview and `klim gc` to remove them; active job/chain locks and `klim/...` branches are preserved. `klim gc` deletes worktree directories completely, so only changes committed on preserved `klim/...` branches survive; uncommitted changes in stale or preserved worktrees are discarded. Entries without a manifest (including pre-manifest legacy worktrees) are skipped as unknown and require manual cleanup. Manifest-less chain run directories under `<data_dir>/chains/<id>/runs/` are reported as `incomplete` by `klim chains runs` and swept by `klim gc` once older than the 5-minute grace period (active chain locks are never touched).
- **`fatal: this operation must be run in a work tree`:** The target repository has `core.bare=true`. If the path has a `.git` entry (a normal checkout with an accidental flag), fix it with `git config --local core.bare false` in that repository and retry the run. If there is no `.git` entry, the path is a genuine bare repository (for example created with `git init --bare`); Klim cannot create worktrees from it, so point `repo_dir` at a normal clone or checkout with a working tree instead.
- **Headless agent rejects reading files outside the repo (`external_directory` / workspace trust):** See [Headless agent external directory & trust permissions](#headless-agent-external-directory--trust-permissions) below.

## Interrupt behavior

A single SIGINT/SIGTERM during a job or chain step terminates the child process group, persists an
`interrupted` report and history row, and writes an `aborted` chain manifest (`stop_reason: "interrupted"`).
If the signal arrives after Runner has committed its report and history row but during the handoff
envelope or final manifest write, the completed step keeps its real `status`, `run_id`, and
`report_file`, while remaining steps are marked `skipped`.

Two narrow cases are accepted behavior rather than bugs:

- **Repeated signal during unwind:** A second Ctrl-C while `manifest.json` has already been written
  but `latest.json` has not can leave `latest.json` pointing at the previous run. `klim chains runs`
  reads `manifest.json` directly and still shows the `aborted` run; the next completed run refreshes
  `latest.json`. The child process group's KILL pass still runs even when a second signal interrupts
  the grace sleep.
- **Interrupt during the final manifest write:** If all steps finished successfully but SIGINT lands
  before `persist_manifest` completes, the run is recorded as `aborted` with all step results
  preserved. The signal preceded acknowledged completion.

## Headless agent external directory & trust permissions

Follow-up jobs and chained runs sometimes ask a headless agent to read a prior report stored under `<data_dir>/reports/` (outside the target repository or isolated worktree). Because headless runs have no interactive approval prompt, sandboxed agents may auto-reject the read (for example, `permission requested: external_directory (...); auto-rejecting`).

Klim intentionally never modifies your agent configuration files. Grant **least-privilege** access only to your Klim reports directory (default `~/.local/share/klim/reports` on Linux, `~/Library/Application Support/klim/reports` on macOS, `%LOCALAPPDATA%\klim\reports` on Windows):

| Agent | CLI flag (`Extra CLI Args` / `--args`) | Persistent config / env |
| --- | --- | --- |
| `agy` | *(none — use config)* | `--settings <json-or-file>` (session-only; allow reads of `<reports_dir>`) (outside `agent_args`) |
| `claude` | *(none — use config)* | `permissions.additionalDirectories` in `~/.claude/settings.json` |
| `opencode` | *(configured in `opencode.json`)* | Allow `external_directory` for `<reports_dir>/*` (and keep `edit` denied) in `~/.config/opencode/opencode.json` |
| `gemini` | `--include-directories <reports_dir>` | `GEMINI_CLI_TRUST_WORKSPACE=true` or `~/.gemini/trustedFolders.json` |
| `codex` | *(none — use config)* | Codex sandbox/profile config |

> [!IMPORTANT]
> Klim rejects directory-override flags (`--add-dir`, `--dir`, `-C`, `--cd`, `--cwd`, `--workdir`, `--project-dir`) and permission/config-override flags (including `--settings`, `--allowedTools`, `--permission-mode`, `--approval-mode`, `--mode`, `--full-auto`, `--no-sandbox`) in `agent_args` because they can widen an agent's working directory, permissions, or sandbox. Flag checks are case/underscore-insensitive for long flags and per-agent for short ones: `-c` is rejected for `codex` (`--config`) but allowed as `--continue` for `claude`/`agy`/`opencode`; `-a` and `-p`/`--profile` are rejected for `codex`, long `--sandbox` is rejected for all agents, and short `-s` sandbox overrides are rejected for `codex`/`claude`/`agy` while allowed for `gemini`/`opencode`. Grant report access via the persistent configuration above (or pass `--settings` when invoking `agy` directly outside `agent_args`), not with `--add-dir`. In `read_only` mode Klim also pins each agent's read-only behavior: `codex -s read-only`, `claude --permission-mode dontAsk`, `gemini --approval-mode default`, and for `agy` (which has no read-only switch) `--settings` denying `write_file(*)`.

> [!NOTE]
> Agent CLI flags, permission names, and config schemas change frequently across releases. Always verify the exact syntax against `<agent> --help` and each agent's current official documentation before applying changes.

---
name: klim-scheduling
description: Sets up and troubleshoots user-level cross-platform scheduled jobs with Klim (`crontab` on Linux, `launchd` LaunchAgents on macOS, and Windows Task Scheduler `schtasks.exe` on Windows). Use when the user asks to schedule recurring repo audits, preview, install, or remove Klim cron/launchd/schtasks entries, or debug missed or locked scheduled runs.
license: MIT
compatibility: Requires the `klim` gem (`gem install klim`) and an OS user scheduler (`crontab`, `launchctl`, or `schtasks.exe`).
metadata:
  author: ozgurulukir
  version: "0.12.1"
  homepage: https://github.com/ozgurulukir/klim
---

# Klim User-Level Scheduling

Configure recurring headless coding-agent jobs strictly at the user level without sudo or system files.

## 1. Detect scheduler backend

```bash
klim doctor --json
```

Check `scheduler_backend` and `scheduler_available`:

- **Linux (`crontab`):** Manages `# BEGIN KLIM MANAGED BLOCK` ... `# END KLIM MANAGED BLOCK` in the current user's crontab (schedules enabled jobs and enabled chains with a `cron_expr`).
- **macOS (`launchd`):** Writes `~/Library/LaunchAgents/io.klim.<job_id>.plist` and `io.klim.chain.<chain_id>.plist` (`StartCalendarInterval`) and loads via `launchctl`.
- **Windows (`task_scheduler`):** Registers `\Klim\klim-job-<job_id>` and `\Klim\klim-chain-<chain_id>` tasks via `schtasks.exe` (`MINUTE`, `HOURLY`, `DAILY`, `WEEKLY`).

## 2. Safe preview-then-install workflow

Always preview before modifying the user's scheduler (`klim cron ...` runs the same command as `klim schedule ...`):

```bash
# 1. Verify enabled jobs and scheduled chains
klim jobs list --json
klim chains list --json

# 2. Preview generated schedule entries
klim schedule preview

# 3. Install or update user-level schedules
klim schedule install

# 4. Confirm active registrations
klim schedule status
```

To remove only Klim-managed entries without affecting other user schedules:

```bash
klim schedule remove
```

## 3. Time zone of scheduled runs

Cron expressions are evaluated in the **host's local time zone**, not UTC. The user crontab, macOS launchd `StartCalendarInterval`, and Windows Task Scheduler `/ST` all default to the machine's local system time, and Klim does not set `TZ` or `CRON_TZ` or convert expression fields to UTC. DST shifts local runs accordingly.

Platform caveats:

- **Linux user crontab:** A `CRON_TZ` or `TZ` line you place *above* `# BEGIN KLIM MANAGED BLOCK` survives `klim schedule install` (Klim only replaces the managed block); any such setting applies to the whole user crontab, including Klim's entries.
- **macOS launchd:** The generated plist has no time-zone key; `StartCalendarInterval` uses the machine's local time zone.
- **Windows Task Scheduler:** `schtasks /Create ... /ST HH:MM` uses the local machine time; there is no UTC conversion.

`klim schedule preview` shows the exact native schedule for `0 2 * * *` with no UTC conversion:

```text
# Linux user crontab
# BEGIN KLIM MANAGED BLOCK
0 2 * * * '<data_dir>/cron-run.sh' 'run' 'nightly-audit' >> '<data_dir>/logs/cron.log' 2>&1
# END KLIM MANAGED BLOCK

# macOS launchd plist (StartCalendarInterval keys)
<key>StartCalendarInterval</key>
<dict>
      <key>Minute</key>
      <integer>0</integer>
      <key>Hour</key>
      <integer>2</integer>
</dict>

# Windows Task Scheduler
schtasks /Create /F /TN '\Klim\klim-job-nightly-audit' /TR '<data_dir>\...\cron-run.cmd' /SC DAILY /ST 02:00
```

## 4. Troubleshooting scheduled runs

- **Missed run or `skipped_locked`:** Klim enforces per-job non-blocking `flock` in `<data_dir>/locks/jobs/<job_id>.lock`. Check `klim history --status skipped_locked --json`.
- **Timeout (`timeout`):** Raise the job's `timeout_sec` (default `300` seconds) with `klim jobs update <job_id> --timeout <sec>` (preview with `--dry-run --json` first), or narrow the prompt.
- **Agent binary not found in cron/launchd (`exit_code: 127`):** Scheduled environments have a minimal `PATH`. Run `klim agents --json` to get `resolved_path` and configure `--bin <resolved_path>` on the job.
- **Inspect scheduler logs:** Read `<data_dir>/logs/cron.log` or run `klim history --status error --limit 5 --json`. `cron.log` is only written by the Linux crontab and macOS launchd schedulers; Windows Task Scheduler entries have no stdout/stderr redirection.

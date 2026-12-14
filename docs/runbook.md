# Runbook

English | [Türkçe](runbook.tr.md)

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
- **Windows:** Windows Task Scheduler (`\Klim\<job_id>` via `schtasks.exe`)

```bash
klim schedule preview
klim schedule install
klim schedule status
klim schedule remove
```

## Troubleshooting

- **Job exits with `skipped_locked`:** Another run for the same `job_id` holds `<data_dir>/locks/<job_id>.lock`. Wait for it to finish or inspect running processes.
- **Job exits with `timeout`:** Increase `--timeout` (default `300` seconds) or narrow the prompt scope.
- **Agent binary not found (`exit_code: 127`):** Run `klim agents` to inspect `PATH` resolution, or set `--bin /full/path/to/agent` on the job.
- **Inspect stderr output:** Check `<data_dir>/reports/audit-<id>-<timestamp>.err.log` or open the `stderr` link in `klim ui`.

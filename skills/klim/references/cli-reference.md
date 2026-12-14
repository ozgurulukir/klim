# Klim CLI Reference

## Commands

| Command | Flags | Output |
|---|---|---|
| `klim run [JOB_ID]` | `--all`, `--dry-run`, `--json` | NDJSON run records with `--json`, table otherwise |
| `klim status` | `--json` | Version, data dir, enabled/total jobs, run summary |
| `klim doctor` | `--json` | OS, Ruby, data dir writability, Git, scheduler, installed agents |
| `klim jobs list` | `--json` | Configured jobs |
| `klim jobs show <id>` | `--json` | Single job definition |
| `klim jobs create` | `--id`, `--name`, `--repo`, `--agent`, `--bin`, `--model`, `--args`, `--source`, `--script`, `--inline-file`, `--prompt`, `--prompt-id`, `--cron`, `--timeout`, `--report-dir`, `--disabled`, `--json` | Created job |
| `klim jobs enable\|disable\|delete <id>` | — | Confirmation line |
| `klim prompts list\|show\|create\|delete` | `--id`, `--title`, `--description`, `--content`, `--file`, `--json` | Prompt records |
| `klim agents` | `--json` | Supported providers (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) and `PATH` status |
| `klim history` | `--job`, `--status`, `--limit`, `--json` | Filtered `history.jsonl` entries |
| `klim reports [JOB_ID]` | `--path` | Latest Markdown report body or resolved file path |
| `klim schedule <preview\|install\|remove\|status>` | — | OS-native user scheduler (`crontab`, `launchd`, `schtasks`) |
| `klim ui` | `--host`, `--port` | Starts local Web UI (default `127.0.0.1:4567`) |
| `klim completion <bash\|zsh\|fish\|pwsh>` | — | Shell completion script |

## Environment Variables

- `KLIM_DATA_DIR` (legacy alias `AUDIT_DATA_DIR`): Override user data directory.
- `KLIM_LANG`: `en` (default) or `tr`.
- `KLIM_UI_HOST` / `KLIM_UI_PORT`: Bind host and port for `klim ui`.
- `AUDIT_DRY_RUN=1`: Skip external agent execution and emit a dry-run Markdown report.

## Exit Codes

- `0`: Success (`ok` or `skipped_locked`).
- `1`: One or more jobs ended in `error` or `timeout`, or scheduler command failed.
- `2`: Invalid CLI syntax, unknown command, unsupported shell, or `ValidationError`.

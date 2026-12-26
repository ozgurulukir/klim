# Agent Instructions

## Package Manager & Runtime
- Use **Bundler** (`bundle install`, `bundle exec ...`) with Ruby (`Gemfile` / `Gemfile.lock`).

## Commands
| Task | Command |
|------|---------|
| Install gems | `bundle install` |
| Run test suite | `bundle exec ruby test/audit_manager_test.rb` |
| Lint Ruby (RuboCop) | `bundle exec rubocop` |
| Syntax check (Ruby) | `shopt -s globstar; for f in exe/klim bin/*.rb bin/klim lib/*.rb lib/audit_manager/**/*.rb test/*.rb klim.gemspec; do ruby -c "$f"; done` |
| Build Ruby gem | `gem build klim.gemspec` |
| Lint shell scripts | `shellcheck bin/setup_cron.sh bin/default_agent_runner.sh examples/sample_file_audit.sh` |
| Headless CLI | `bundle exec exe/klim --help` (`run`, `status`, `doctor`, `jobs`, `chains`, `chain`, `prompts`, `agents`, `history`, `reports`, `schedule`, `cron`, `gc`, `ui`, `completion`, `version`) |
| Shell completion | `bundle exec exe/klim completion <bash\|zsh\|fish\|pwsh>` |
| Start dashboard UI | `bundle exec ruby bin/ui.rb` (listens on `127.0.0.1:4567`) |
| Run all enabled jobs | `bundle exec ruby bin/runner.rb` |
| Run single job | `bundle exec ruby bin/runner.rb <job_id>` |
| Dry-run sample file job | `AUDIT_DRY_RUN=1 bundle exec ruby bin/runner.rb <job_id>` |
| Preview user crontab | `./bin/setup_cron.sh --preview` |

## External References
| Need | File |
|------|------|
| Overview & quickstart | `README.md`, `docs/getting-started.md` |
| Practical workflows & use cases | `docs/use-cases.md` |
| Architecture, locking, timeouts, security | `docs/architecture.md` |
| HTTP endpoints, CLI exit codes, JSON/JSONL schemas | `docs/api-and-data-contracts.md` |
| Env vars & user data dir layout | `docs/config-reference.md` |
| Setup, crontab operations, troubleshooting | `docs/runbook.md` |

## Key Conventions & Guardrails
- Keep all runtime state under the platform user data dir (`Platform.default_data_dir`: XDG on Linux, `~/Library/Application Support/klim` on macOS, `%LOCALAPPDATA%\klim` on Windows; override with `KLIM_DATA_DIR`).
- Keep all operations user-level: operate only on the user data dir and user-level schedulers (`crontab` on Linux, `~/Library/LaunchAgents` on macOS, `schtasks.exe` on Windows); leave `/etc`, `/var/log`, and `/usr/local/bin` untouched.
- Invoke external commands (`git`, audit scripts, headless agent CLIs) with `Open3` argument arrays (`pgroup: true` in `lib/audit_manager/process_runner.rb`, used by `Runner`) so timeout termination cleans up child processes and prevents command injection.
- Preserve per-job `flock` (`LOCK_EX | LOCK_NB`) in `<data_dir>/locks/<job_id>.lock`, per-chain `flock` in `<data_dir>/locks/chain-<chain_id>.lock`, and atomic `tmp` + `File.rename` writes in `lib/audit_manager/job_store.rb`, `lib/audit_manager/prompt_store.rb`, and `lib/audit_manager/chain_store.rb`.
- Keep English (`en`) as canonical default for code, CLI commands/flags, `docs/*.md`, `README.md`, and `skills/`; maintain Turkish (`tr`) in `locales/tr.yml`, `README.tr.md`, and `docs/*.tr.md`.
- Keep `lib/audit_manager/agent_registry.rb` and `bin/default_agent_runner.sh` aligned for supported headless agents (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`); default `source_type` is `prompt` (`inline` and `file` remain supported).
- Keep UI bound to `127.0.0.1` by default; keep `File.realpath` + extension (`.md`, `.err.log`) guards on `GET /reports` and HTML/URL sanitization in `lib/audit_manager/markdown_renderer.rb`.
- Keep default audit prompts and example scripts read-only against target repos.
- Add or update Minitest cases in the matching `test/*_test.rb` file (subclassing `AuditManagerTestCase` from `test/test_helper.rb`, using isolated `Dir.mktmpdir` and `KLIM_DATA_DIR`) when changing runner, store, renderer, or UI behavior.

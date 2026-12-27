# Contributing to Klim

Thank you for contributing to Klim! Contributions of bug reports, documentation improvements, tests, and pull requests are welcome.

## Development setup

Prerequisites:

- Ruby `>= 3.2.0`
- Bundler
- Git
- Optional: `shellcheck` for linting shell scripts under `bin/` and `examples/`

```bash
git clone https://github.com/ozgurulukir/klim.git
cd klim
bundle install
```

## Verification checks

Run the checks that match your change before opening a pull request:

```bash
# Run Minitest suite
bundle exec ruby test/audit_manager_test.rb

# Ruby lint (required by CI)
bundle exec rubocop

# Ruby syntax check
shopt -s globstar
for f in exe/klim bin/*.rb bin/klim lib/*.rb lib/audit_manager/**/*.rb test/*.rb klim.gemspec; do
  ruby -c "$f"
done

# Shell script lint (if shell files changed)
shellcheck bin/setup_cron.sh bin/default_agent_runner.sh examples/sample_file_audit.sh

# Build gem package
gem build klim.gemspec
```

## Coding and architecture conventions

- **User-level only:** Keep all runtime state under the platform user data directory (`Platform.default_data_dir`: XDG on Linux, `~/Library/Application Support/klim` on macOS, `%LOCALAPPDATA%\klim` on Windows). Never touch `/etc`, `/var/log`, or `/usr/local/bin`.
- **Safe command execution:** Invoke external commands with `Open3` argument arrays rather than shell string interpolation.
- **Atomic writes & locking:** Preserve per-job non-blocking `flock` in `<data_dir>/locks/<job_id>.lock` and atomic tempfile + `File.rename` writes in stores.
- **Isolated tests:** Add or update Minitest cases in the matching `test/*_test.rb` file (inheriting from `AuditManagerTestCase`) using `Dir.mktmpdir` and an isolated `KLIM_DATA_DIR` path.
- **Canonical language:** Keep code, CLI commands/flags, `README.md`, `docs/*.md`, and `skills/` in English (`en`). Update Turkish counterparts (`locales/tr.yml`, `README.tr.md`, `docs/*.tr.md`) when user-facing text or docs change.

## Pull request process

1. Fork the repository and create a feature branch from `master`.
2. Make focused commits describing what changed and why.
3. Verify the test suite, RuboCop lint, syntax checks, and gem build pass locally.
4. Open a pull request using the repository PR template.

## License

By contributing, you agree that your contributions will be licensed under the [MIT License](LICENSE).

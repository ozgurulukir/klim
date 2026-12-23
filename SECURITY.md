# Security policy

## Supported versions

Only the latest published release line receives security fixes.

| Version | Supported | Notes |
| --- | --- | --- |
| `0.7.x` | Yes | Current release line |
| `0.6.x` | No | Previous release line; security fixes require upgrading to `0.7.x` |
| `< 0.7.0` | No | Upgrade to `0.7.x` for current security fixes (including the `0.5.1+` `ProcessRunner` child-process `PWD`, `GIT_*`, and `BUNDLE_*` repository isolation) |

## Reporting a vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Instead, report vulnerabilities privately through **GitHub Private Vulnerability Reporting**:

1. Go to `https://github.com/ozgurulukir/klim/security/advisories/new`.
2. Include a clear description of the issue, affected version, OS/Ruby environment, and minimal steps to reproduce.

## Security model and boundaries

- **Local loopback UI:** `klim ui` binds to `127.0.0.1:4567` by default and does not include authentication. Do not expose it directly to untrusted networks. When bound to a loopback address, requests with non-loopback `Host` headers are rejected, which blocks DNS-rebinding pages from reaching the UI. Trailing-dot loopback `Host` headers (`localhost.` / `127.0.0.1.`) are also rejected (403) when bound to loopback, fail-closed consistent with rack-protection. An intentional non-loopback bind (`0.0.0.0`, a LAN address, ...) permits any `Host` header, so only use one on a trusted network.
- **User-level scope:** Klim operates solely within the current user's data directory and user-level schedulers (`crontab`, `~/Library/LaunchAgents`, `schtasks.exe`).
- **Command execution:** External commands are invoked via `Open3` argument arrays without shell interpolation, and prompt-only jobs execute directly in Ruby.
- **Process & repository isolation:** `ProcessRunner.build_child_env` (`lib/audit_manager/process_runner.rb`) aligns `PWD` with the target repository or isolated worktree and unsets `OLDPWD`, `INIT_CWD`, `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, `GIT_COMMON_DIR`, `GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_SUPER_PREFIX`, `BUNDLE_GEMFILE`, `BUNDLE_BIN_PATH`, `BUNDLER_SETUP`, and `BUNDLER_VERSION` (plus `bundler/setup` in `RUBYOPT`) for `git`, headless agent CLIs, and runner scripts. UI-spawned runners (`lib/audit_manager/web/helpers.rb#build_spawn_env`) unset only `CONTEXT_UNSET_ENV_KEYS` (`OLDPWD`, `INIT_CWD`, and the `GIT_*` keys above), set `PWD`, `KLIM_DATA_DIR`, `AUDIT_DATA_DIR`, and `AUDIT_DRY_RUN`, and inherit Bundler variables (`BUNDLE_*`, `BUNDLER_*`, `RUBYOPT`) from the dashboard process. Explicit directory flags (`--dir` for `opencode`, `-C` for `codex`) are also passed so parent-directory context cannot leak across repositories.
- **Report serving & Markdown:** `GET /reports` enforces `File.realpath` containment and `.md` / `.err.log` extensions; `MarkdownRenderer` sanitizes raw HTML and unsafe URL schemes.

# Security policy

## Supported versions

Only the latest published release line receives security fixes.

| Version | Supported | Notes |
| --- | --- | --- |
| `0.7.x` | Yes | Current release line |
| `0.6.x` | No | Previous release line; security fixes require upgrading to `0.7.x` |
| `< 0.7.0` | No | Upgrade to `0.7.x` for current security fixes (including the `0.5.1+` child-process `PWD`, `GIT_*`, and `BUNDLE_*` repository isolation) |

## Reporting a vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Instead, report vulnerabilities privately through **GitHub Private Vulnerability Reporting**:

1. Go to `https://github.com/ozgurulukir/klim/security/advisories/new`.
2. Include a clear description of the issue, affected version, OS/Ruby environment, and minimal steps to reproduce.

## Security model and boundaries

- **Local loopback UI:** `klim ui` binds to `127.0.0.1:4567` by default and does not include authentication. Do not expose it directly to untrusted networks. When bound to a loopback address, requests with non-loopback `Host` headers are rejected, which blocks DNS-rebinding pages from reaching the UI. Trailing-dot loopback `Host` headers (`localhost.` / `127.0.0.1.`) are also rejected (403) when bound to loopback, fail-closed consistent with rack-protection. An intentional non-loopback bind (`0.0.0.0`, a LAN address, ...) permits any `Host` header, so only use one on a trusted network.
- **User-level scope:** Klim operates solely within the current user's data directory and user-level schedulers (`crontab`, `~/Library/LaunchAgents`, `schtasks.exe`).
- **Command execution:** External commands are invoked via `Open3` argument arrays without shell interpolation, and prompt-only jobs execute directly in Ruby.
- **Process & repository isolation:** Child processes (`git`, headless agent CLIs, runner scripts, and UI-spawned runners) receive a sanitized environment with `PWD` explicitly aligned to the target repository or isolated worktree, `OLDPWD` / `INIT_CWD` / `GIT_*` / `BUNDLE_*` cleared, and explicit directory flags (`--dir` for `opencode`, `-C` for `codex`) passed so parent-directory context cannot leak across repositories.
- **Report serving & Markdown:** `GET /reports` enforces `File.realpath` containment and `.md` / `.err.log` extensions; `MarkdownRenderer` sanitizes raw HTML and unsafe URL schemes.

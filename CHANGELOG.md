# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

## [0.13.0] - 2026-12-29

### Added

- **Bounded handoff `data` and strict key validation (#326):** Handoff `data` is capped in depth, key/string length, and serialized bytes (`KLIM_HANDOFF_DATA_MAX_BYTES`, default 8192), `blocker` is capped at 300 bytes and promoted to a first-class envelope/manifest field, and strict chains enforce `handoff_keys` / `handoff_data_keys` after capping so required keys cannot disappear silently.
- **Default-branch worktree base and opt-in fetch (#327):** Worktree runs with an empty `base_ref` now cut from the repository's default branch (`origin/<branch>` via `refs/remotes/origin/HEAD`, else the local default branch, else `HEAD`) instead of implicitly using `HEAD`, recorded as `worktree_base_source: "default_branch"`. `KLIM_FETCH_BEFORE_RUN=1` / `--fetch` opts into inert `git fetch --prune origin` before base resolution; `default_branch` is exposed in inspection, prompts, reports, and history.
- **Dirty / non-default branch safety gate (#328):** Worktree runs warn on a dirty target tree or a checked-out branch other than the default branch; `KLIM_REQUIRE_CLEAN_REPO=1` / `--require-clean` refuses the run with a persisted error record and remediation instead of cutting a worktree. History records and chain step manifests now carry `default_branch`, `base_commit`, and `dirty_tree`.
- **Autocommit and hook controls (#329):** `KLIM_AUTOCOMMIT=0` skips the finalize `git add -A` / `git commit` and preserves the dirty worktree and branch for inspection; `KLIM_RUN_HOOKS=1` allows the repository's own hooks on the finalize commit while keeping inert env and `commit.gpgsign=false`. Default behavior still commits with `--no-verify` and no repo hooks.
- **Chain prompt profiles and token expansion (#330):** Chains support `prompt_preamble` / `prompt_suffix` (`--preamble-file` / `--suffix-file`, 16,384-byte cap each) prepended/appended around each step's prompt while keeping the `klim-handoff` output contract last. `<data_dir>/repos.json` stores per-repo profiles (`base_ref`, `default_branch`, `gh_slug`, `gates`, `invariants`, `test_isolation`) supplying `{{repo.*}}` tokens alongside `{{chain_id}}`, `{{step_index}}`, `{{total_steps}}`, and `{{job_id}}`; unknown tokens stay literal. Script jobs receive `KLIM_CHAIN_PROMPT_PREAMBLE` and expanded env values.
- **Chain wall-clock budget and cleanup (#332, #334):** `--max-duration <sec>` (0 = unlimited, max 604,800) caps a chain run; a step that cannot fit in the remaining budget stops with `stop_reason: "budget_exhausted"`, skips remaining steps without changing status, clamps the step timeout, and reports remaining budget on timeout. `klim chains run --cleanup[=success|always]` removes the run's preserved worktrees and `klim/...` branches (never on interrupts), records cleanup results in the manifest, and prints exact next-cleanup hints by default.
- **Active runs, lock inspection, and chain validation (#333, #331):** `klim status` (and `GET /api/status`) now include `active_runs` for currently held job/chain locks; `klim locks [--json] [--prune]` lists active and stale locks and removes only unheld locks under `LOCK_EX | LOCK_NB`. `klim chains run --exclusive` holds `<data_dir>/locks/chains.lock` to serialize chain runs globally. `klim chains validate <CHAIN_ID|--file PATH> [--check-refs] [--json]` performs read-only lint with actionable fix hints, and `klim chains create/update --strict` refuses to save on error findings.

### Fixed

- **Structured inline handoff truncation (#324):** Oversized handoff envelopes are structurally reduced into always-valid JSON with `data_truncated: true` and a `full_handoff_file` pointer instead of byte-slicing a JSON fence, and the next step's prompt names the full handoff file.
- **Unambiguous `continue: false` contract (#325):** The output contract now states that `continue: false` stops the chain, ignores it on the final step with a warning, introduces `skip: true` for no-op steps, and emits a manifest warning for `severity=info` stops with empty `data`; dry-run handoffs emit `continue: true`.
- **Job `agent_args` validation at save time (#319):** `JobStore#normalize_and_validate` now enforces `AgentRegistry.validate_agent_args!` with the effective `agent_type`, so `klim jobs create --args` and direct `JobStore#save`/`#validate` reject directory overrides, sandbox/approval bypass flags, bare `--`, and malformed shell quoting immediately instead of persisting a job that fails at run time.
- **Interrupted status across the dashboard and summaries (#320):** The dashboard status filter and dropdown now reuse `AuditManager::VALID_STATUSES`, interrupted runs appear in the status chips and needs-attention panel, and `HistoryStore#summary` / `#dashboard_summary` (plus `klim status`) include an `interrupted` count so status counts add up to `total`.
- **Repo-inspect discovery hardening (#317):** `POST /api/repo-inspect` now fails closed when `GitInspector.discover_local_repos` raises, falling back to configured roots rather than returning a 500.
- **Repo-inspect containment now includes discovered local repos:** `POST /api/repo-inspect` accepted only the Klim install root and configured jobs' `repo_dir` roots, while the job form's quick-pick dropdown lists `GitInspector.discover_local_repos` results (e.g. any Git repo under `~/Projects`). Picking a fresh repo such as `~/Projects/rubik-web` therefore failed verification with "Path is not a configured local repository." even though the UI offered it. Discovered repos (and their descendants) are now allowed roots too; arbitrary existing paths outside every allowed root still return `403`.
- **Detached HEAD refuses worktree runs under `KLIM_REQUIRE_CLEAN_REPO=1` (#357):** A clean detached HEAD or a target repo whose branch is unknown now emits the worktree-base warning by default and fails closed under the strict clean-repo gate (including when `base_ref` is set), persisting an error record with remediation instead of cutting a worktree from a fallback base. `KLIM_REQUIRE_CLEAN_REPO=0` keeps warn-only behavior.
- **`cron_overlap` lint hint reflects scheduled-chain locking (#358):** `klim chains validate` now explains that scheduled chain commands never pass `--exclusive`, pointing operators to staggered cron schedules or an external ordering runner; `--exclusive` remains available for opt-in manual runs.

### Changed

- **Docs deployment trigger & dependency bump (#318):** Added a GitHub Actions workflow that triggers `docs-site` deployment on `README*.md` / `docs/**` changes, set `GH_REPO` and a timeout on the trigger job, and bumped `puma` to 8.2.1.

## [0.12.1] - 2026-12-27

### Security & Hardening

- **Inherited Git config isolation (#309):** `ProcessRunner.build_child_env` now clears `GIT_CONFIG_PARAMETERS`, `GIT_CONFIG_COUNT`, `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`, and all `GIT_CONFIG_KEY_*` / `GIT_CONFIG_VALUE_*` overrides inherited from the parent process, so caller Git settings cannot redirect target-repo inspection, worktree operations, or agent runs.
- **Store symlink containment & UTF-8 normalization (#308):** `ChainStore` refuses symlinked run directories and manifests and enforces `File.realpath` containment within the runs root; stores normalize untrusted UTF-8 via `TextNormalizer.normalize_value` before validation.
- **Bulk job creation bounds (#311):** `POST /api/jobs` caps bulk creation at 500 jobs and validates every definition before writing any record; plain-text error halts now set `Content-Type: text/plain`.

### Fixed

- **Chain interrupt persistence (#305, #307, #309):** `SIGINT`/`SIGTERM` now records aborted chain manifests, interrupted job results, preserved worktrees/branch/child PIDs, and skipped remaining steps; `interrupt_context` is cleared per step and job, handoff envelopes are written only after step records are committed, and repeated signals still terminate the child process group. `bin/runner.rb` exits with a signal-conventional status instead of a raw backtrace.
- **Handoff fence parsing (#309):** Closing fences for `json klim-handoff` blocks are matched only at line start so inline triple backticks inside JSON strings cannot truncate the block.
- **CLI completions & draft intents (#310):** Added `--base-ref` to `bash`/`zsh`/`fish`/`pwsh` completions, aligned `klim history --status` help with valid statuses, fixed `klim gc` summary output, and generated safe Bash draft intents.
- **Dashboard JS isolation, accessibility & error handling (#303, #312):** Wrapped each `public/js/*.js` module in a strict-mode IIFE over a shared `window.KlimUI` namespace; replaced plain `Tab` indentation with `Ctrl+Tab`, preserved focus on submit, paused polling while a dialog is open or paused, and kept form drafts intact on HTTP errors so failed bulk creates are never reported as successful.

### Changed

- **Packaging, CI & docs (#313):** Packaged `config.ru` in the gem, gated Markdown lint in CI, and aligned English and Turkish docs with the v0.12.0 implementation.

## [0.12.0] - 2026-12-26

### Added

- **Per-job `base_ref` for isolated worktrees (#301):** Opt-in `base_ref` on `klim jobs create`/`update` (`--base-ref`), the web job form, and `/api/jobs` lets worktree jobs cut their `klim/<job_id>/<ts>` branch from a chosen revspec (branch, remote-tracking ref such as `origin/main`, tag, or commit) instead of implicitly stacking on `HEAD`. Save-time validation mirrors `git check-ref-format` and run-time resolution uses inert `rev-parse --verify` (Klim never fetches; unresolvable refs fail with a fetch hint). Branch priority is continued chain branch > previous step's worktree branch > `base_ref` > `HEAD`, so chain stacking stays unchanged. The effective ref and its source are recorded as `worktree_base_ref` / `worktree_base_source` in history, shown in the report Worktree Summary and the agent prompt, and exported as `AUDIT_BASE_REF` for script jobs.

### Changed

- **Worktree finalize commit identity (#302):** Klim's own leftover-changes commit no longer substitutes a hardcoded `Klim Bot <klim@localhost>` identity; it now uses the target repo's own git configuration (local > global `user.name`/`user.email`, honoring `GIT_AUTHOR_*`/`GIT_COMMITTER_*` env). Operators who need a dedicated bot identity for scheduled runs can pin one via the new `KLIM_COMMIT_USER_NAME` / `KLIM_COMMIT_USER_EMAIL` env vars, and can additionally opt into a no-trailers agent prompt rule (forbidding `Co-Authored-By:`/`Signed-off-by:` trailers and repo identity changes) via `KLIM_NO_COMMIT_TRAILERS=1` — trailer/identity guidance stays off by default so personal global agent instructions keep applying (see `docs/config-reference.md`).
- **Scheduler decomposition (#299):** `AuditManager::Scheduler` remains the public facade while cron validation, LCS diffing, and Linux/macOS/Windows backends move into `Scheduler::CronParser`, `Scheduler::UnifiedDiff`, `Scheduler::CrontabBackend`, `Scheduler::LaunchdBackend`, and `Scheduler::TaskSchedulerBackend`, with component-level tests.
- **Dashboard asset modularization (#299):** `public/app.js` and `public/style.css` are split into ordered `public/js/*.js` modules and `public/css/*.css` partials loaded from `views/layout.erb` without a bundler, preserving execution and cascade order and per-module strict mode.

## [0.11.0] - 2026-12-26

### Added

- **Headless resource editing (#296):** `klim jobs update`, `klim chains update`, and `klim prompts update` edit saved records in place (flags not passed leave the stored field untouched; no change flag is exit 2), with `--dry-run`/`--json`, agent-args denylist and workspace-consent validation for jobs, inline/file source transitions matching the web form, clean exit-2 failure for a running job, and a CLI-settable `report_dir` (the web form drops it).

### Changed

- **Agent skill teaching:** `skills/klim` now teaches in-place `update` edits (including merged-record `--dry-run` validation) and stale-worktree `gc`; `skills/klim-scheduling` routes timeout fixes through `klim jobs update` instead of hand-editing store JSON; both skills note the `cron`/`schedule` alias, and the CLI reference lists `KLIM_NO_UPDATE_CHECK` and the legacy `AUDIT_DATA_DIR` alias.
- **Deferred #295 nits (#297):** `HistoryStore#dashboard_page` serves the common unfiltered, unsorted page from the warm snapshot cache plus a bounded tail read; `ResourceId` validation messages now state the 1-64 character/start-character rule for every resource type; `AgentRegistry.command_preview` is derived from `preview_spec` (including read-only pins) and agent types are whitespace-normalized consistently; the JS preview assembly is a pure function executed under node in tests and runner-script token checks use boundary matching; web helper submodules are self-contained (constants moved to their consuming submodule, core aliases kept); `WorktreeManager.canonical_path` is the single full-realpath helper shared by both runners; `AtomicFile.load_records` refuses oversized store files instead of buffering them unbounded.
- **Dashboard history & i18n payload (#293):** `HistoryStore#dashboard_page` now tallies the summary, job-scoped status counts, filtered total, and page slice in a single reverse pass (sorted views collect the filtered set in the same pass), and `views/layout.erb` embeds only the active locale's JS translations merged over the English fallback via `I18n.js_translations`.
- **SSOT deduplication (#291):** `CLICommands#cmd_doctor` delegates to `SystemInspector#doctor_report`; bounded UTF-8 JSON reading lives in `AtomicFile.read_utf8_json`; `WorktreeManager.canonical_candidate` is shared with `WorktreeGC`; resource-ID validation and case-insensitive clash checks live in the new `ResourceId` module used by all stores.
- **Agent command previews (#292):** `AgentRegistry` profiles carry a declarative `preview_spec` (shipped to the job form via `all_with_status`) and `public/app.js` renders live previews generically from it, mirroring `build_command` and the shipped runner scripts instead of hardcoding per-agent flags.
- **Web layer decomposition (#290):** `Web::Helpers` split into `SecurityHelpers`, `FormattingHelpers`, `UrlHelpers`, `AnalyticsHelpers`, and `ProcessHelpers` submodules, and log parsing/report-path validation extracted from dashboard routes into `AuditManager::Web::LogParser` (route entry points kept as delegators).

## [0.10.0] - 2026-12-25

### Added

- **Dedicated Jobs tab & Dashboard Overview/List views:** Moved Jobs into its own `/jobs` tab with summary stats and search/status/repo/agent filters, and added an Overview / List view switcher to the dashboard (`/`) with a KPI health bar, Needs Attention, Repository Health, and Agent Performance panels. Overview mode reads summary, count, and page from a single locked `HistoryStore#dashboard_page` snapshot and uses CSP-compliant native `<progress>` bars without inline styles.
- **Grouped views across Jobs, Chains & Reports:** Added repo/chain grouping and collapsible cards to Jobs and Chains, repo and job grouping to Reports, and a repo-grouped step picker to the chain form with repo filter and search toolbar, per-step repo/agent/timeout metadata badges with vertical connectors, Basics / Pipeline Steps / Schedule & Handoff fieldsets, auto-slug Chain ID, cron presets, and a collapsible AI chain drafter (expanded when prefilled).
- **Rack web entry point & DI seams:** Added `config.ru` and `AuditManager::Web::Server.build_app` / `start!` with `DashboardApp.build` to decouple app construction and bind/port validation from class-load time, plus `SecurityHeaders` and `RequestContext` (`X-Request-Id` + `req_id` log correlation) Rack middleware. Unified JSON/HTML error handling through `api_request?` / `render_error` and consolidated `/api/status` and `/api/prompts` into `Web::Routes::API`. Added backward-compatible injection seams for `env`/`dry_run` in `Config`, clock/ID generators in `Runner` and `ChainRunner`, `command_runner` in `ScriptStore` and `Scheduler`, and `spawner` in `UpdateChecker`.
- **Isolated Linux cron launcher (`cron-run.sh`):** Moved `KLIM_DATA_DIR` and `PATH` out of global crontab assignments into an atomic `0700` per-data-dir POSIX launcher so Klim no longer leaks environment variables into unrelated user cron jobs or hits Vixie cron `MAX_ENVSTR` limits. Existing managed blocks are updated in-place to preserve crontab ordering, warnings fail fast before mutation, and a newly created launcher is rolled back if crontab installation fails.

### Security & Hardening

- **CLI & history loading:** Lazily initialized CLI stores and runners so `help`, `version`, and `completion` do not create data directories on disk, and streamed filtered CLI history queries through `HistoryStore#filtered_page` instead of loading all records.
- **Rendering, sanitization & search:** Blocked protocol-relative URLs in `MarkdownRenderer`, stripped invisible Unicode format characters in `LogSanitizer.strip_escape_sequences`, and centralized UTF-8-safe Turkish search folding in `TextNormalizer.fold_search` across dashboard, jobs, and library routes.
- **Web routes & worktree finalization:** Added allowlisted `ext` support to `POST /api/script-check`, preserved the `/jobs` return path on job toggle/delete/run triggered from `/jobs`, applied `SecurityHeaders` to static assets, 404s, 500s, and early halts, and checked `git diff --name-only` and `git rev-parse --short HEAD` exit statuses in `WorktreeManager#finalize_changes!`.
- **Bounds & races:** Bounded chain and worktree JSON reads and unified diff hunks during construction, capped bulk report deletion batch size before path validation, handled a `list_runs` directory race, and emitted abbreviation IDs only on first use to prevent duplicate HTML IDs.
- **Test isolation (#288):** Scrubbed ambient `AUDIT_*` environment variables in shipped script test helpers and direct shipped-script invocations so tests pass reliably when run inside a Klim job.

### Fixed

- **Schedule & report robustness:** Reported installed state from scheduler status even when the generated preview fails so cron Remove stays available, and unlinked dangling `.err.log` symlinks cleanly in `ReportStore#delete_report!`.
- **Duration & timestamp display:** Showed durations over 24h with a days component and a multi-year sanity cap, added `datetime` and localized titles to time tags, and hid empty dashboard stderr links.

### Chore & Tooling

- **Docs & screenshots:** Updated README screenshots to the current UI.
- **Tests & CI:** Added coverage for DI seams, Rack middleware, Linux launcher isolation, grouped views, CLI laziness, sanitization, and report/worktree edge cases.

## [0.9.0] - 2026-12-25

### Added

- **Web UI shared foundation (#275):** Unified compact duration formatting with server-side sorting for recent runs, accessible native dialogs replacing blocking confirms, localized relative timestamps, labelled table headers, collapsible navigation on small screens, and a high-contrast dark theme with a media-aware `theme-color`. Live polling now pauses while a dialog is open or a field is focused so reloads cannot dismiss pending confirmations or destroy typed filters.
- **Dashboard, Reports & Runtime Logs declutter (#271, #272, #273):** Collapsed secondary dashboard row actions into an accessible disclosure menu, made bulk-run buttons show the enabled job count, turned the status breakdown into filter chips, and de-emphasized dirty-tree/worktree annotations so colour stays reserved for run status. Reports gained neutral stderr badges with byte size, a renamed latest badge, pagination with select-all checkboxes, and a path-validated bulk-delete endpoint that checks every path before deleting any file. Runtime Logs dropped the inner scroll container so long entries are never clipped, use `#<line>` consistently as the first identifier column, and gained an opt-in auto-refresh toggle that pauses while the search field is focused.
- **Prompt/chain library & Schedule install state (#274, #276):** Added a localized search filter to the prompt library (with Turkish dotted/dotless-I folding on query and haystack), distinguished chain schedule and policy chips with labels and action tooltips, and replaced the binary schedule badge with up-to-date/differs/not-installed/error states plus a unified managed-block diff, excluded paused-job counts, and a collapsed PATH disclosure.
- **Configurable draft timeout:** Raised the default AI draft timeout from 60s to 120s and added `KLIM_DRAFT_TIMEOUT_SEC` (validated to `1..86400`, falling back to the default on invalid or out-of-range values) via `Config::DEFAULT_DRAFT_TIMEOUT_SEC`; `AgentDrafter`, `ChainDrafter`, and `ResourceDrafter` now default to the configured timeout and the EN/TR waiting messages render the effective value.

### Security & Hardening

- **UTF-8 validation at scheduler, store & worktree boundaries (#258, #264, #268, #269):** Validated crontab stdout/stderr and worktree manifest bytes as UTF-8 at the read boundary, scrubbed scheduler CLI output (`crontab`, `launchctl`, `schtasks`) before string operations, and degraded invalid `cron_expr` values through encoding rescues instead of aborting the operation, so non-UTF-8 bytes can no longer return HTTP 500 on `/cron` routes, mask the real no-crontab error, or abort the whole `WorktreeGC` sweep. `AtomicFile.load_records` now rejects invalid UTF-8 in hand-editable stores (jobs, prompts, chains) with an actionable `ValidationError` instead of crashing mid-request during hydration.
- **Markdown heading IDs & abbreviation IALs (#256, #260, #270):** Prefixed all Markdown heading IDs and rewrote fragment links to match, closed the IAL `auto_ids` bypass, deduplicated IDs only for rendered abbreviation IALs in document order (by object identity for shared containers), excluded unrendered abbreviation IALs from fragment targets, escaped standalone-image figcaption alt text, and normalized fragment links so TOC entries, manual links, and emitted IDs stay consistent.
- **Agent arguments & PowerShell 5.1 shims (#229, #238, #239):** Validated `agent_args` against the effective agent type with verified read-only modes (including pinning the codex read-only sandbox), hardened the shipped Bash/PowerShell runner scripts and Windows dispatch checks, and failed safe on unreadable enumeration directories.
- **Worktree branch creation & GC orphan sweep (#259, #266):** Made branch creation atomic with D/F ref-collision retry and fail-closed object-format lookup, gave each private no-hooks directory a lifetime owner `flock` claimed before creation, and extended `WorktreeGC` to sweep orphaned `klim-no-hooks-*` dirs (with `removed_no_hooks` / `skipped_active_no_hooks` / `failed_no_hooks` summary keys and a non-zero `klim gc` exit on failures) while preserving the hook-free isolation the directory exists to provide.
- **Process I/O bounds & history snapshots (#232, #233):** Imposed strict subprocess/log I/O caps, guarded special files in `read_log`, froze cached snapshot strings, and made the dashboard read summary, count, and page from one locked history snapshot (reusing cached status counts on the unfiltered dashboard instead of re-parsing the whole history file on every load).
- **Scheduler Windows & Linux hardening (#262, #267):** Supported `!` and `%` in a Windows `KLIM_DATA_DIR`/`PATH` by relocating launchers to a fixed hashed directory outside an unsafe data dir and escaping `%` as `%%` in batch content, while keeping the strict `/TR` rejection as defense in depth; widened crontab error handling, clarified Windows failure reports, scoped the Windows `!` rejection to `/TR`, and rescued `SystemCallError` on Linux paths.
- **Web & runner hardening:** Loop-read JSON bodies to survive short reads, hardened Markdown rendering and Sinatra request boundaries, surfaced script-store errors on the job form instead of overwriting them, hardened runner TOCTOU/worktree rollback/lock-symlink safety, and guarded the sample audit script's Git probes so clean repos report `0` under `pipefail`.

### Fixed

- **Cron page, dashboard & logs robustness:** Guarded `/cron` against corrupt store JSON (rendering its preview-unavailable state instead of HTTP 500), reported malformed managed blocks as unavailable (`:error`) rather than missing while keeping Remove visible, hardened crontab marker parsing with balanced/paired validation shared between status diff and mutation, capped rendered diff lines, distinguished preview failures from status failures with EN/TR messages, allowlisted the dashboard status filter (unknown values normalize to no filter), rejected non-string `report_files[]` entries with `400` instead of `500` while preserving report filters across bulk-delete redirects, fixed dark-mode print contrast, and aligned duration formatting to be Numeric-only like `HistoryStore`.

### Chore & Tooling

- **Shipped runner trusted-wrapper contract (#261, #265):** Documented that the shipped runner scripts mirror `AgentRegistry.build_command` but do not re-enforce `validate_agent_args!` — Klim's `Runner` validates `agent_args` in Ruby before spawning, so the scripts are trusted wrappers — with a test pinning that a dangerous `agent_args` job is rejected before the script runs.
- **Tests & CI:** Split `audit_manager_test.rb` into domain test files and fixed Windows PowerShell 5.1 dispatch test selection under MSYS2 path conversion so the shim tests run on Windows CI.

## [0.8.0] - 2026-12-24

### Breaking Changes

- **Custom scripts are skipped during dry-run (#158):** `Runner#run_script` no longer executes `--source inline` or `--source file` scripts when `AUDIT_DRY_RUN=1` (affecting `klim run --dry-run`, `klim chains run --dry-run`, and UI dry-runs). They now receive the same synthetic dry-run Markdown report and `klim-handoff` envelope as prompt jobs, with no runner opt-in to execute them during dry-run. Invoke scripts directly if you need to test script-specific dry-run behavior.
- **Unsupported `AUDIT_DEFAULT_AGENT_TYPE` fails fast:** Setting `AUDIT_DEFAULT_AGENT_TYPE` to an unsupported provider now raises an error instead of falling back silently.

### Added

- **Stale worktree garbage collection (`klim gc`) & `core.bare` pre-flight check (#157):** Added `klim gc [--dry-run] [--json]` (`AuditManager::WorktreeGC`) to remove stale ephemeral worktrees tracked by per-worktree metadata manifests under `<data_dir>/worktree_meta/<short-dir>.json`. Active job and chain locks are skipped via nonblocking `flock`, GC runs are serialized with `_worktree_gc.lock`, unidentifiable or escaping entries are skipped, `git worktree prune` runs best-effort, and `klim/...` branches are preserved. Added a `core.bare` pre-flight check in `WorktreeManager#with_isolated_worktree` with actionable `git config --local core.bare false` remediation. Updated CLI help, `bash`/`zsh`/`fish`/`pwsh` completions, EN/TR docs, and the skill CLI reference.

### Security & Hardening

- **Process spawning, inert Git & worktree isolation (#201, #207, #219, #220):** Fixed `ProcessRunner` argv spawning by passing the explicit `[cmdname, argv0]` pair to `Open3` and validating flattened `String` arguments (previously `[env, argv]` ran singletons through the shell, dropped the argument on two-arg commands, and raised `ArgumentError` on three or more). Routed worktree Git calls—including the finalize commit and `WorktreeGC`—through `git_capture`'s inert-config helper with a private per-process empty hooks directory (`Dir.mktmpdir`), `gpgsign=false`, `--untracked-files=all` on `git status`, and fail-closed `ValidationError` when the inert env is unavailable or `git < 2.31`. Expanded `PATH`-resolved agent binaries to absolute paths, preserved worktrees on interrupts, cleaned up failed creation, hardened `cmd.exe` quoting and Git filter discovery (`--null`), and delegated Web UI `build_spawn_env` to `ProcessRunner.build_child_env`.
- **Markdown sanitizer & bounded rendering (#204):** Closed sanitizer bypasses and bounded report rendering in `MarkdownRenderer`.
- **Runner scripts on PowerShell 5.1 & POSIX (#205, #219):** Neutralized `=`-bearing Git driver names via `GIT_CONFIG_*` overrides alongside inert `hooksPath`/`fsmonitor` settings; fixed PowerShell 5.1 native stderr safety and argument escaping (`ProcessStartInfo`/`CommandLineToArgvW`, `.cmd`/`.bat` quoting, host-matched `.ps1` dispatch with host binary guard, bare `--` rejection) and achieved `Shellwords` parity across Bash and PowerShell runners. Bounded and case-sensitized PowerShell scans and fixed branch/work-tree/`CDPATH` handling.
- **Agent arguments & validation parity (#206):** Aligned `agent_args` validation with supported flags and documentation.
- **Scheduler safety & Windows task quoting (#211, #221):** Hardened Windows scheduled tasks, serialized scheduler mutations with a per-user lock path, isolated Windows item errors, quoted `cmd` metacharacters in `windows_quote_arg` with normalized `/TR` slashes, and tightened cron validation.
- **Worktree finalize hook bypass, short paths & full diagnostics (#156):** Passed `--no-verify` on the ephemeral finalize `git commit` (now executed through inert Git config via #201), shortened worktree directory names to fixed 12-hex-char names to stay under Linux's 108-byte `AF_UNIX` `sun_path` limit (keeping human-readable job ID and timestamp in the branch name and manifest), added atomic `<data_dir>/worktree_meta/<short-dir>.json` manifests (retained when cleanup fails), and persisted full untruncated Git output via `WorktreeFinalizeError#raw_output` into `.err.log`.
- **Stores, locking & encoding (#208, #209):** Serialized lifecycle operations, bounded log archives, fixed PowerShell syntax checks, prevented an infinite loop in `HistoryStore#cap_oversized_line`, and hardened encoding handling, ID uniqueness, and partial-failure behavior across stores.
- **Web request, route & UI hardening (#199, #214, #215, #218):** Returned `4xx` instead of `500` for malformed JSON bodies, invalid-encoding bytes (such as raw `0xFF`), NUL bytes in paths, unrescued `ValidationError`, non-scalar log fields, and `agents: nil`; returned HTTP `409` (`JobLockedError`) when toggling or deleting a running job; guarded `repo-inspect` and allowed-roots `realpath` against `ArgumentError`; failed closed on `report_url` outside allowed roots and hid `nil` report links; preserved API job fields, validated form args, scrubbed JSON encoding, restored `@prefill_intent`, and fixed polling baseline, path matching, and view escaping.
- **CLI & drafter hardening (#200, #213):** Validated CLI arguments, sanitized errors/reports, and aligned JSON contracts. Escaped PowerShell dry-run intents via a collapsed single-quoted `$Intent` literal, guarded `timeout_sec_value` against non-finite floats (`Infinity`/`NaN`), narrowed execution rescues to `SystemCallError`, `ArgumentError`, and `EncodingError` while preserving the sanitized `{ok: false}` contract, matched `.ps1` extensions case-insensitively, passed explicit script extensions to `check_syntax`, derived chain dry-run `agent_bin` from config instead of hardcoding `opencode`, and propagated `workspace_mode` into suggested jobs.

### Changed

- **Centralized domain defaults in `Config`:** Encoded timeout (`300`), nightly schedule (`02:00`), `workspace_mode` (`read_only`), `source_type` (`prompt`), handoff mode, enabled flags, timeout bounds, and inline-report cap in `AuditManager::Config`, and UI host/port defaults in `Platform`. Wired `AUDIT_DEFAULT_AGENT_TYPE` and `AUDIT_DEFAULT_AGENT_BIN` (honoring the legacy alias when blank) into `JobStore` hydration and CLI creation; new jobs and drafts now default `repo_dir` to the first configured job or current working directory instead of Klim's install directory.

### Fixed

- **Chain handoff parsing, worktree scoping & probes (#158, #210):** Added a narrow single-layer quote-unescape fallback in `ChainHandoff.extract` when a fenced handoff block starts with escaped object quotes (`{\"continue\": true}`), linearized handoff parsing, clarified the injected prompt to request raw unescaped JSON, scoped worktree context, and fixed discovery/probes. Removed a dead fence helper and unlocked explicitly.
- **Shell completions (#212):** Handled `--lang` in multiple positions and value-taking options across generated completion scripts.
- **Cleanup warning isolation (#201):** Guarded the worktree cleanup warning against sanitizer failures so cleanup errors cannot mask the original run error.
- **Windows inline migration CRLF & portability:** Normalized CRLF on Windows inline script migration and fixed Windows test portability.

### Chore & Tooling

- **Docs parity & security policy (#159, #216, #220):** Added `test_documented_workspace_modes_match_allowed_modes` to assert skill docs and `jobs create --workspace` help text match `JobStore::ALLOWED_WORKSPACE_MODES`; aligned config, data layout, `README`, `SECURITY.md`, and `CONTRIBUTING.md` with the implementation; updated `SECURITY.md` supported release line to `0.8.x`.
- **Test isolation & coverage (#217):** Isolated test fixtures, strengthened concurrency, completion, and draft coverage, and fixed POSIX fake-`bash` shim PATH recursion (`/bin/sh` shebang).

## [0.7.4] - 2026-12-21

### Security & Hardening

- **Scheduler validation & installation (#141, #142):** Validated cron schedules and managed blocks before install/remove, rejecting descending ranges with steps, nested managed blocks, and doubled-percent `cmd.exe` commands instead of silently rewriting them. Installed every-minute (`* * * * *`) launchd jobs via an empty `StartCalendarInterval` instead of skipping them with a warning, and hardened cross-platform Windows/cron validation.
- **Store consistency & locking (#140):** Serialized per-path log rotation under a stable lock with a size re-check and unique archival of existing `.1` backups, took per-chain locks across deletion and artifact removal (refusing deletion while a chain run is active), and made `HistoryStore#count` skip malformed lines so `/api/status` `total_runs` matches visible history (#124, #125, #138). Added concurrency and count coverage.
- **Agent output & draft encoding (#143):** Preserved valid multibyte UTF-8 in mis-tagged subprocess output (e.g. `LANG=C`) using `force_encoding` + `scrub` instead of encode-first (which produced `U+FFFD`), and routed prompt-source jobs through the git-inspection fallback so a raising inspection no longer aborts the run before report/history persistence.
- **CLI, web & renderer correctness (#142):** Corrected JSON flags, sanitization, path guards, and job creation forms; fixed a renderer test whose unreferenced footnote made URL-scheme sanitization assertions pass vacuously.

### Fixed

- **Suggested-job workspace mode (#149):** AI chain drafts carrying write or autonomous workspace modes now display each suggestion's mode and worktree implications in the review step, so the existing batch-create consent is informed. Unknown modes fall back to `read_only` and all values use `textContent`.
- **Cross-platform shell setup (#140):** `bin/setup_cron.sh` now falls back to `id -un` when `$USER` is unset.

### Chore & Tooling

- **CI matrix & worktree builds (#144):** Disabled GPG signing in worktree commits, added a 3-OS smoke matrix, scoped the full Ruby matrix to Ubuntu, and limited shellcheck to Linux runners.
- **Dependencies (#145, #146):** Bumped `minitest` to 6.1 and added the `minitest-mock` companion for the Ruby 3.2-3.4 matrix; bumped the GitHub Actions group (CodeQL init/analyze).
- **Docs:** Clarified the README title to state the project's purpose.

## [0.7.3] - 2026-12-20

### Security & Hardening

- **Runner scripts & agent argument guards (#117):** Moved injected isolation flags after extra args in all three shipped agent runner scripts so a last-flag-wins agent cannot be reconfigured by job data; normalized guard tokens for long `=value` options and attached/combined short forms to match `AgentRegistry`, with parity tests. Sanitized generic `run_script` errors so CR/ESC/bidi controls cannot reach reports or `.err.log`, and resolved `pwsh`/`bash` interpreters through `AgentRegistry` with an actionable diagnostic when missing.
- **Store filesystem safety (#118):** Made history retention atomic with a temp file plus rename, enforced the byte budget on cumulative line size, and coordinated all readers and writers on a stable lock file. Kept job reads side-effect free, ran the legacy inline-script migration under the jobs-store lock with rechecks and copy verification, made concurrent script creates atomic under the scripts-store lock, and unlinked in-root error-log symlinks on report deletion instead of deleting their targets.
- **Scheduler validation & locking (#121):** Validated numeric bounds in cron fields and each comma-list segment independently, mapped cron weekday `7` to launchd Sunday `0`, and locked Linux crontab read-modify-write across install and remove.
- **CLI robustness (#116):** Mirrored `OptionParser` prefix matching in global `--lang` extraction so abbreviated option values stay with their owning option, and sanitized bootstrap errors and flag parsing diagnostics.
- **UI & log hardening (#120):** Validated the listen port on both the CLI and direct `bin/ui.rb` load, and stripped invisible Unicode format characters except ZWJ/ZWNJ in the log sanitizer.

### Fixed

- **Run status survives retention failures (#123):** `HistoryStore#append` now wraps retention filesystem failures in `RetentionError` and logs them as warnings, so a durable run result is not replaced by a duplicate error report and the remaining batch continues. Extended the shared-lock retention test to cover `count`.
- **Update-check cache freshness (#120):** Treated a future `checked_at` as stale so the cached RubyGems update status refreshes instead of being trusted indefinitely.

### Chore & Tooling

- **Release workflow (#119):** Restricted the RubyGems release job to the canonical repository, verified the release tag matches the gem version before pushing, and pinned `gem push` to the exact built version. Aligned security, config, and release docs with the supported `0.7.x` line.

## [0.7.2] - 2026-12-19

### Fixed

- **Chains & Dashboard bulk runs (#96):** Flagged missing chain step jobs in the Chains view and disabled empty bulk runs; aligned bulk-run enablement with the server-side job-store guard and strict enabled-job checks so disabled-only selections cannot start a run. Added EN/TR locale strings and UI coverage for missing steps, disabled-only jobs, and both bulk-run buttons.

### Changed

- **Web JSON responses (#97):** Routed all API, draft, and error JSON responses through one helper that sets `application/json` and the intended HTTP status consistently, with explicit 404/500 in error handlers; extended status coverage for CSRF 403, 422, and 201 paths.

## [0.7.1] - 2026-12-17

### Security & Hardening

- **Agent & CLI flag guards (#93):** Rejected `--cd` directory override flags in `agent_args` and flags embedded in combined short-option tokens; handled empty tokens during agent argument normalization and hardened CLI argument parsing and diagnostic output (#66-#69).
- **Web & store isolation (#70, #71, #78-#80):** Enforced origin checks, `repo-inspect` containment, and report-root isolation in the Web UI; made report allocation atomic and locked history reads.
- **Runtime & config hardening (#64, #65, #72-#75):** Normalized `agent_bin` paths, skipped repo inspection on dry-run lock contention, and hardened agent overrides, log reads, worktree cleanup, and timeouts.

### Fixed

- **Scheduler validation & warnings (#77, #94):** Validated cron fields without backtracking regexes, rejected descending ranges in lists, and emitted warnings on lossy step conversions or when Windows conversion drops a wildcard hour.
- **Chains & i18n (#63, #76):** Honored `stop_on_error` for `invalid_output` handoff failures; enabled YAML aliases, ranked `Accept-Language` by `q`-value, and added locale parity guards.
- **Update check & docs (#81, #82):** Invalidated cached update status when the installed version is newer than the cached `latest_version`, aligned documented CLI contracts and skill versions with code, and activated doc-consistency tests.

### Chore & Tooling

- **RuboCop & CI lint:** Added a pragmatic `.rubocop.yml` (`TargetRubyVersion: 3.2`, `rubocop-minitest`, all `Security/*` and shadowing cops enabled), fixed existing offenses (including shadowed exceptions, duplicate branches, and blockless `File.open` lock handling), and added a dedicated `lint` job to CI.

## [0.7.0] - 2026-12-16

### Added

- **Cache-first RubyGems update check (`AuditManager::UpdateChecker`):**
  - Added `klim version --check [--json]` and `klim doctor [--json] [--no-update-check]` to check RubyGems (`rubygems.org/api/v1/versions/klim/latest.json`) with short timeouts (`2s` open / `3s` read) and 24-hour local caching (`<data_dir>/update_check.json`).
  - Added zero-latency passive CLI update notices on TTY `stderr` for interactive non-JSON commands (never emitted on `klim run`, `--json`, or completions) and opt-out via `KLIM_NO_UPDATE_CHECK=1`.
  - Added Web UI integration: a subtle navigation indicator on **System** when an update is available, non-blocking background refresh with a 10-minute offline cooldown, and an on-demand **Check for Updates** action (`POST /system/check-updates`) with copyable `gem update klim` command on `/system`.
- **Opt-in inline report context for sandboxed agents:** Added `context_report_path` / `KLIM_INLINE_REPORT_MAX_BYTES` support so sandboxed agents can receive bounded report context safely (#59).
- **Adaptive Dashboard polling:** Web UI polls `/api/status` adaptively while jobs are running and keeps localized JS strings, accessible chain step controls, and contrast consistent (#57).

### Security & Hardening

- **Web UI & repo inspection hardening (#56, #62):** Blocked cross-site repo inspection, neutralized untrusted Git config/filters/submodules during inert repo inspection, gated API job writes, tightened request shape validation, and broadened AI draft flag gates.
- **Markdown renderer hardening (#55):** Sanitized raw HTML and Kramdown IAL attributes, and decoded named HTML entities before validating URL schemes.
- **Store & file-permission hardening (#52):** Refused to overwrite corrupt JSON stores, isolated inline scripts, tightened file modes (`0600`), and closed a history trim race condition.
- **Scheduler escaping & validation (#54, #62):** Used domain-correct escaping for `crontab` and Windows `cmd.exe`, validated IDs and env sinks, converged scheduler installs, and fixed Windows env quoting and cron warning reporting.

### Fixed

- **Runner & scripts (#53):** Preserved failed worktrees for inspection, bounded process drains, accepted fractional timeouts, validated PowerShell agent arguments, and aligned shipped example scripts with default runner flags.
- **CLI, completions & i18n (#58):** Validated `klim ui` bind and file inputs, fixed i18n interpolation, restored Bash `chains` completion, and added shell completion parity guards.
- **CI, docs & test isolation (#51, #60):** Pinned GitHub Actions, aligned minimum Ruby version, updated stale documentation, and isolated test env vars (`KLIM_DATA_DIR`, `KLIM_LANG`, `AUDIT_DRY_RUN`, `KLIM_NO_UPDATE_CHECK`).

## [0.6.0] - 2026-12-15

### Breaking Changes

- **Removed built-in prompts and sample job bootstrap:** Klim no longer seeds default prompts (`repo-audit`, `weekly-changes`, `security-check`, `docs-sync`) or the `sample-local-audit` job on first run. Fresh installations initialize empty `jobs.json` and `prompts.json` via bootstrap, while `chains.json` is created lazily on the first chain save, so users explicitly author only the prompts and jobs they want. Creating or saving a `prompt`-mode job with an empty `audit_prompt` now fails fast with a `ValidationError` instead of falling back to a built-in template.

### Added

- **Autonomous isolated Git worktree mode (`worktree_autonomous`):** Enables end-to-end automated branch/PR workflows (commit, push isolated `klim/<job>/<ts>` branch, open/update/merge PRs) while prompting the agent not to push to `main`/`master` or force-push (prompt guidance, not Git-level enforcement).
- **Chain branch reuse across sequential worktree steps:** In a linear chain, consecutive `worktree_autonomous` steps on the same repository reuse the previous step's exact `klim/...` branch via `KLIM_PREV_WORKTREE_BRANCH`, while `worktree_write` steps create a new `klim/...` branch based on the previous step's branch, supporting multi-agent `fix -> review -> update -> merge` pipelines.
- **Explicit Web UI consent for write/autonomous escalation:** Creating a new job or escalating an existing job to `worktree_write` or `worktree_autonomous` in the Web UI now requires acknowledging an explicit risk consent checkbox (with server-side enforcement on `POST /jobs` and `POST /jobs/:id`); headless CLI workflows remain unaffected.
- **Interactive Enabled/Paused status toggles & structured chain log parsing:** Added dedicated `Status` columns with `.status-dot` interactive toggle pills and dimmed paused rows across Dashboard and Chains, and added structured log parsers for chain summary and step lines in Runtime Logs (`/logs`).

### Changed

- **Dropped legacy `agy_bin` output from saved jobs:** `JobStore` no longer emits the redundant `"agy_bin"` key when saving or hydrating jobs (read-only fallback for legacy `jobs.json` entries is preserved), and removed the unused `Config#default_agy_bin` alias.
- **Updated Agent Skill & documentation:** Added full `klim chains` lifecycle commands and `worktree_autonomous` guidance to `skills/klim/SKILL.md`, refreshed EN/TR docs for empty-store bootstrap, and updated anonymized Web UI screenshots.

### Fixed

- **UTF-8 handoff extraction & Chains UI regressions:** Scrubbed invalid UTF-8 byte sequences during `klim-handoff` extraction so multi-byte reports never fail parsing; fixed the missing `ui.dashboard.no_runs_yet` i18n key on `/chains`, stacked linear pipeline step pills vertically to prevent wrapping/dangling arrows, and tightened Dashboard table spacing so right-edge action buttons never clip.

## [0.5.2] - 2026-12-15

### Changed

- **Unified Runtime Logs Workbench (`GET /logs`):** Replaced horizontally clipped raw log cards with a single tabbed workbench (`?source=ui-spawn` / `?source=cron`) featuring a default **Structured** stream for JSONL run entries (status badge, localized `<time>`, job/agent/mode metadata, duration, direct **Report** link, and expandable pretty-printed JSON payload), a **Raw** console view with line wrapping (`?view=raw`), synchronized search with live match count, UTF-8 scrubbing, and actionable empty states.
- **Cross-view Web UI harmony:** Aligned top-right `Refresh` controls across Reports, Logs, and System pages, harmonized filter search inputs across views, wrapped long schedule preview lines in `Schedule`, and compacted `Target Repo` columns on the Dashboard to prevent horizontal overflow.
- **Security & Runbook documentation:** Updated `SECURITY.md` supported versions (`>= 0.5.1`) and process-isolation boundaries, and documented least-privilege headless agent external-directory and trust permissions (`agy`, `claude`, `opencode`, `gemini`, `codex`) in `docs/runbook.md` and `docs/runbook.tr.md`.

### Fixed

- **System Diagnostics & Agents (`GET /system`):** Fixed `resolved_path` and `command_preview` field lookups so installed agents display their actual resolved binary path and invocation pattern instead of `Not found in PATH` / `—`, and disabled the `Create Job` button for missing built-in agents (keeping `custom` enabled).
- **Dashboard (`GET /`):** Removed the duplicated `Recent Runs` pagination bar that had appeared beneath the `Repo Jobs` table and localized close/refresh `aria-label` attributes.
- **Global `[hidden]` CSS rule:** Added `[hidden] { display: none !important; }` so dynamically toggled controls (such as the Logs `Wrap` button) stay hidden when inactive.

## [0.5.1] - 2026-12-15

### Fixed

- **Child process working-directory and environment leakage fixed across all agent and Git invocations:**
  - Added `AuditManager::ProcessRunner.build_child_env` and `ProcessRunner.capture` to update `PWD` to the target `chdir` (with Windows backslash normalization) and scrub inherited `OLDPWD`, `INIT_CWD`, `GIT_*`, and Bundler variables (`BUNDLE_*`, `BUNDLER_*`, `bundler/setup` in `RUBYOPT`) before spawning child agents, scripts, or Git commands. This prevents agents such as `opencode run` (which prefer `process.env.PWD` over `process.cwd()`) from inspecting the directory where `klim` or `klim ui` was launched instead of the target repository or isolated `AgentDrafter` tempdir.
  - Routed `GitInspector` and `WorktreeManager` Git commands through `ProcessRunner.capture` so parent `GIT_DIR`/`GIT_WORK_TREE` variables cannot redirect repository inspection or worktree operations.
  - Passed explicit working-directory flags (`--dir` for `opencode run`, `-C` for `codex exec`) in `AgentRegistry.build_command`, `Runner`, `AgentDrafter`, `bin/default_agent_runner.sh`, and `bin/default_agent_runner.ps1` unless overridden in `agent_args`.
  - Scrubbed parent context environment variables in Web UI background runner spawns (`Helpers#build_spawn_env`) and added an explicit directory-scoping rule to read-only job prompts.

## [0.5.0] - 2026-12-15

### Security

- **Web UI hardened against CSRF, DNS rebinding, and inline script injection.** Added localhost `Origin`/`Referer`/`Sec-Fetch-Site` CSRF validation, strict loopback `Host` header authorization, security response headers, and removed `'unsafe-inline'` from the Content Security Policy by moving inline scripts and styles into `public/app.js` and CSS.
- **CodeQL ReDoS and DOM XSS alerts resolved.** Replaced polynomial backtracking fenced-JSON and slug regexes in `ChainHandoff`, `AgentDrafter`, `ChainDrafter`, and `ResourceDrafter` with linear `O(n)` scanners, and constructed script edit links in `public/app.js` using `data-script-name` + `encodeURIComponent` instead of assigning raw DOM attributes to `href`.
- **Path-traversal and scheduler injection guards added across runtime boundaries.** Validated hand-edited job and chain IDs in `Runner`, `ChainRunner`, `SystemInspector`, and macOS `Scheduler` (`launchd` plist paths) before constructing filesystem paths; validated crontab fields before rendering managed blocks; and sanitized diagnostic log lines (stripping CR/LF, control bytes, and bidi controls) via `AuditManager::LogSanitizer`.

### Added

- **Unified `AuditManager::ReportStore`:** Consolidated report persistence, atomic `.md`/`.err.log` writes, atomic `latest-<id>.md` symlink/copy updates, same-second collision suffixing (`-2`, `-3`, ...), symlink-escape root guards, metacharacter-safe `Dir.children` listing, UTF-8 scrubbing, and `latest-<id>.md` re-pointing/cleanup on report deletion.
- **Modular Web UI & Core Error Hierarchy:** Extracted `DashboardApp` from `bin/ui.rb` into `lib/audit_manager/web/` (`dashboard_app.rb`, `helpers.rb`, and 5 route modules) and introduced `AuditManager::Error` and `AuditManager::ValidationError`.

### Changed

- **Aligned headless agent CLI flags across `AgentRegistry`, Bash/PowerShell runners, and Web UI preview:**
  - Automatically pass write-mode auto-edit flags for `worktree_write` jobs (`--mode accept-edits` for `agy`, `--permission-mode acceptEdits` for `claude`, `--approval-mode auto_edit` for `gemini`) while respecting explicit user overrides in `agent_args`.
  - Respect explicit sandbox/bypass overrides in `agent_args` for `codex`, and pass `--` before positional prompts for `claude -p`, `codex exec`, and `opencode run` so leading-dash prompts are never misparsed as flags.
  - Synchronized `workspace_mode` changes into the Web UI live command preview.
- **Docs & skills cleanup:** Removed legacy environment variable aliases from docs and skills, clarified seeded prompts in getting-started guides, and documented chains and `worktree_write` in the README skills summary.

### Fixed

- **Empty `KLIM_UI_HOST` binding fixed.** Treating an empty `KLIM_UI_HOST` as unset now keeps the dashboard bound to `127.0.0.1` instead of falling back to `0.0.0.0`.
- **Report directory and `.err.log` edge cases fixed.** `JobStore` now rejects filesystem roots and regular files as `report_dir`; `Runner`, `SystemInspector`, and `klim reports` fall back safely when `report_dir` is empty or missing; and `.err.log` downloads return `text/plain; charset=utf-8`.
- **Cross-platform shell script fixes.** Guarded empty `EXTRA_ARGS` expansion in `bin/default_agent_runner.sh` for Bash 3.2 (macOS) under `set -u`, used case-sensitive flag checks in `bin/default_agent_runner.ps1`, and guarded `grep` in `examples/sample_file_audit.sh` so clean repos report `0` under `pipefail`.

## [0.3.0] - 2026-12-14

### Added

- **Reports Archive (`GET /reports`):** Browse, search, filter by job, download (`.md` via `?download=1`), and safely delete (`POST /reports/delete`) generated Markdown reports and matching `.err.log` files across all allowed report directories.
- **System Diagnostics & Agents (`GET /system`):** Web UI equivalent of `klim doctor` and `klim agents` showing Klim version, platform, Ruby version, writable user data directory, Git binary, user scheduler backend, and local headless coding-agent CLI availability with one-click `Create Job` shortcuts (`/jobs/new?agent_type=...`).
- **Duplicate / Clone Job (`GET /jobs/new?clone_from=<id>`):** Clone any existing job's repository, agent, prompt, schedule, and inline/file script settings into a new job form.
- **Dashboard `Dry-Run All` & Run History Pagination:** Added a `Dry-Run All` button next to `Run All Enabled` and URL-synchronized pagination (`page`, `per_page`: 25/50/100) for run history.

### Changed

- Upgraded `puma` requirement to `>= 7.2.1, < 9.0` (`puma 8.2.0`) and bumped GitHub Actions workflow actions.
- Clarified `prompt` vs. `inline` vs. `file` execution modes and custom script environment contract across English/Turkish docs and Agent Skills (`skills/klim/`).

### Fixed

- Localized remaining Web UI HTTP `403`/`404` and scheduler fallback error messages into `locales/en.yml` and `locales/tr.yml`.
- Fixed CSS custom property references (`--ink-muted` / `--ink`) on the topbar language switcher and updated Turkish README doc table links.

## [0.2.3] - 2026-12-14

### Security

- Upgraded `puma` from `6.6.1` to `7.2.4` (`~> 7.2, >= 7.2.1`) to resolve four high-severity Dependabot advisories related to PROXY Protocol v1 parsing.

### Added

- Added repository community health files (`CONTRIBUTING.md`, `SECURITY.md`, GitHub issue and PR templates).
- Added optimized Dependabot (`.github/dependabot.yml`) and CodeQL (`.github/workflows/codeql.yml`, `.github/codeql/codeql-config.yml`) configurations for Ruby and JavaScript.

## [0.2.2] - 2026-12-14

### Added

- Agent Skills (`skills.sh` / `agentskills.io` compliant) under `skills/klim/` and `skills/klim-scheduling/` installable via `npx skills add ozgurulukir/klim`, written in canonical English and platform-agnostic across Linux, macOS, and Windows.
- Packaged `skills/**/*` in `klim.gemspec` and documented `npx skills` installation in `README.md` and `README.tr.md`.

### Fixed

- Prevented protocol-relative open redirect (`//attacker.com`) in `GET /lang/:locale` when parsing `Referer`.
- Escaped inline `confirm(...)` dialog strings via `JSON.generate` (`js_str` helper) across Dashboard, Prompts, Scripts, Schedule, and Logs views so quotes in job/prompt titles cannot break JS syntax.
- Standardized fallback empty/error Markdown report headers in `Runner#format_report_body` to canonical English.

## [0.2.1] - 2026-12-14

### Removed

- Removed `.env.example` and the `dotenv` runtime dependency so running `klim` inside another repository never auto-loads that repository's `.env` file.

### Changed

- Updated configuration docs (`docs/config-reference.md` and `docs/config-reference.tr.md`) with Linux/macOS (`export`) and Windows PowerShell (`$env:`) environment variable examples.

## [0.2.0] - 2026-12-14

### Added

- Dependency-free i18n (`AuditManager::I18n` with `locales/en.yml` and `locales/tr.yml`) using English (`en`) as canonical default and Turkish (`tr`) as secondary locale.
- Web UI language switcher (`EN / TR`) in the topbar backed by `GET /lang/:locale`, `klim_lang` cookie, `?lang=` query parameter, `KLIM_LANG` env var, and `Accept-Language` fallback.
- Global CLI `--lang <en|tr>` flag and `KLIM_LANG` support while keeping all CLI commands, subcommands, and flags canonical English.
- Locale-aware first-run seed defaults for `Config#bootstrap!` and `PromptStore#bootstrap!` (English by default, Turkish when `tr` is selected).
- Bilingual documentation structure: canonical English `README.md` and `docs/*.md` paired with Turkish `README.tr.md` and `docs/*.tr.md` with cross-language links.

### Changed

- Localized all Web UI views, forms, tables, empty states, inline JavaScript status messages, page titles, and flash notices across Dashboard, Jobs, Prompts, Scripts, Schedule, Logs, and Reports.
- Removed stale single-agent (`AGY`-only) application branding references from docs, templates, CSS keyframes, and `bin/setup_cron.sh`.

## [0.1.1] - 2026-12-14

### Added

- `klim doctor [--json]` command to inspect OS/platform, Ruby version, writable user data directory, Git availability, native scheduler backend (`crontab`, `launchd`, `task_scheduler`), and installed headless agents.
- `KLIM_UI_HOST` and `KLIM_UI_PORT` environment variable support (alongside `AUDIT_UI_HOST` / `AUDIT_UI_PORT`) and `KLIM_DATA_DIR` propagation in Web UI background runner spawns.
- Additional default repo discovery roots for macOS (`~/Developer`) and Windows (`~/source/repos`) using `Platform.resolve_home`.

### Fixed

- First-run bootstrap (`Config#bootstrap!`) now seeds `sample-local-audit` with `source_type: "prompt"` and `repo_dir: Dir.pwd` instead of pointing to the read-only gem installation directory with an inline Bash script.
- `ScriptStore#check_syntax` now resolves `bash` via `PATH` and skips cleanly on systems without Bash (e.g., native Windows) instead of hardcoding `/bin/bash`.
- Fixed commit hash and message interpolation (`git_info.dig("commit", ...)`) in direct Ruby prompt runner and dry-run Markdown output.
- Added `doctor` and `schedule` subcommands to `bash`, `zsh`, `fish`, and `pwsh` shell completion scripts.

## [0.1.0] - 2026-12-14

### Added

- Headless CLI (`klim`) for managing jobs, reusable prompts, headless coding agents, run history, reports, and user-level scheduling.
- Multi-agent support (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) with read-only prompt execution and `--dry-run` / `--json` modes.
- Dynamic shell completion scripts for `bash`, `zsh`, `fish`, and PowerShell (`pwsh`).
- Cross-platform user data directory resolution (Linux XDG, macOS Application Support, Windows LocalAppData) with `KLIM_DATA_DIR` / `AUDIT_DATA_DIR` overrides.
- User-level multi-platform scheduler: `crontab` on Linux, `launchd` LaunchAgents on macOS, and Windows Task Scheduler (`schtasks.exe`) on Windows.
- Optional local Web UI dashboard (`klim ui`, bound to `127.0.0.1:4567`) with safe Markdown rendering, script/prompt libraries, live running indicator, and log viewer.

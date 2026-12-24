#!/usr/bin/env bash
set -euo pipefail

# Klim standard multi-agent runner (used by default inline templates and standalone scripts).
# Environment variables provided by the runner:
#   AUDIT_JOB_ID, AUDIT_JOB_NAME, AUDIT_REPO_DIR, AUDIT_PROMPT, AUDIT_WORKSPACE_MODE,
#   AUDIT_AGENT_TYPE, AUDIT_AGENT_BIN, AUDIT_AGENT_MODEL, AUDIT_AGENT_ARGS, AUDIT_AGY_BIN
#   KLIM_CHAIN_PROMPT_SUFFIX (chain steps only): previous-step context plus the
#   klim-handoff output contract; appended to the prompt so script jobs get the
#   same chain context as prompt jobs.
#
# Trusted wrapper: Klim validates a job's agent_args in Ruby
# (AgentRegistry.validate_agent_args!) before invoking this script, so this
# script does NOT re-enforce the forbidden/dangerous flag denylist. Run jobs
# through `klim run` / `bin/runner.rb` (which validates), and never pass
# untrusted AUDIT_AGENT_ARGS to this script directly: a dangerous flag here
# both suppresses the isolation default below and reaches the agent.

AGENT_TYPE="${AUDIT_AGENT_TYPE:-agy}"
AGENT_BIN="${AUDIT_AGENT_BIN:-${AUDIT_AGY_BIN:-agy}}"
AGENT_MODEL="${AUDIT_AGENT_MODEL:-}"
AGENT_ARGS_RAW="${AUDIT_AGENT_ARGS:-}"
WORKSPACE_MODE="${AUDIT_WORKSPACE_MODE:-read_only}"
REPO_DIR="${AUDIT_REPO_DIR:-$(pwd)}"
JOB_NAME="${AUDIT_JOB_NAME:-Repo Job}"
PROMPT_BODY="${AUDIT_PROMPT:-Produce a read-only repository audit report in Markdown.}"

CDPATH='' cd -- "$REPO_DIR"
PWD="$(pwd)"
export PWD
unset OLDPWD INIT_CWD GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_SUPER_PREFIX

# Mirror GitInspector::INERT_GIT_OPTIONS and neutralize repo-local hooks,
# fsmonitor, signature checks, and clean/smudge/process filters so read-only
# git probes cannot execute untrusted repository config.
INERT_HOOKS_DIR="$(mktemp -d 2>/dev/null || true)"
if [ -n "$INERT_HOOKS_DIR" ]; then
  chmod 700 "$INERT_HOOKS_DIR"
  trap 'rm -rf -- "$INERT_HOOKS_DIR"' EXIT
fi
INERT_GIT_OPTS=(-c core.fsmonitor=false --no-optional-locks --no-pager -c log.showSignature=false)
if [ -n "$INERT_HOOKS_DIR" ]; then
  INERT_GIT_OPTS+=(-c "core.hooksPath=$INERT_HOOKS_DIR")
else
  INERT_GIT_OPTS+=(-c core.hooksPath=)
fi

# GIT_CONFIG_* overrides (highest precedence) require git >= 2.31 and handle
# filter driver names containing '=' that cannot be expressed with `-c key=value`.
git_version_at_least_2_31() {
  local version_out major minor
  version_out="$(git --version 2>/dev/null)" || return 1
  version_out="${version_out%%$'\n'*}"
  version_out="${version_out%$'\r'}"
  if [[ "$version_out" =~ ^git\ version\ ([0-9]+)\.([0-9]+) ]]; then
    major=$((10#${BASH_REMATCH[1]}))
    minor=$((10#${BASH_REMATCH[2]}))
    [ "$major" -gt 2 ] || { [ "$major" -eq 2 ] && [ "$minor" -ge 31 ]; }
  else
    return 1
  fi
}

INERT_GIT_READY=0
GIT_SKIP_REASON=""
if ! git_version_at_least_2_31; then
  printf 'Warning: skipping repository git probes because git >= 2.31 is required for GIT_CONFIG_* overrides.\n' >&2
  GIT_SKIP_REASON="skipped: git < 2.31"
else
  _cfg_tmp="$(mktemp 2>/dev/null || true)"
  if [ -n "$_cfg_tmp" ] && git "${INERT_GIT_OPTS[@]}" config --list --null >"$_cfg_tmp" 2>/dev/null; then
    INERT_GIT_COUNT=0
    while IFS= read -r -d '' _cfg_entry; do
      _cfg_key="${_cfg_entry%%$'\n'*}"
      case "$_cfg_key" in
        filter.*.clean|filter.*.smudge|filter.*.process|filter.*.required)
          _cfg_setting="${_cfg_key##*.}"
          _cfg_driver="${_cfg_key#filter.}"
          _cfg_driver="${_cfg_driver%.*}"
          if [ "$_cfg_setting" = "required" ]; then _cfg_value="false"; else _cfg_value=""; fi
          export "GIT_CONFIG_KEY_${INERT_GIT_COUNT}=filter.${_cfg_driver}.${_cfg_setting}"
          export "GIT_CONFIG_VALUE_${INERT_GIT_COUNT}=${_cfg_value}"
          INERT_GIT_COUNT=$((INERT_GIT_COUNT + 1))
          ;;
      esac
    done < "$_cfg_tmp"
    rm -f -- "$_cfg_tmp"
    export GIT_CONFIG_COUNT="$INERT_GIT_COUNT"
    INERT_GIT_READY=1
  else
    [ -n "$_cfg_tmp" ] && rm -f -- "$_cfg_tmp"
    printf 'Warning: skipping repository git probes because git config --list --null failed.\n' >&2
    GIT_SKIP_REASON="skipped: git config unavailable"
  fi
fi

inert_git() {
  git "${INERT_GIT_OPTS[@]}" "$@"
}

# Remove the private hooks dir before `exec` (which replaces the shell and
# would otherwise bypass the EXIT trap).
run_agent_cmd() {
  if [ -n "$INERT_HOOKS_DIR" ]; then
    rm -rf -- "$INERT_HOOKS_DIR"
    INERT_HOOKS_DIR=""
  fi
  trap - EXIT
  exec "${CMD[@]}"
}

if [ "$INERT_GIT_READY" -eq 1 ]; then
  GIT_BRANCH="(not a git repository)"
  GIT_STATUS="(not a git repository)"
  GIT_LAST_COMMIT="(none)"
  if [ "$(inert_git rev-parse --is-inside-work-tree 2>/dev/null || true)" = "true" ]; then
    GIT_BRANCH="$(inert_git symbolic-ref --quiet --short HEAD 2>/dev/null || echo 'detached')"
    GIT_STATUS="$(inert_git status --short 2>/dev/null | head -n 50 || true)"
    [ -z "$GIT_STATUS" ] && GIT_STATUS="(clean)"
    GIT_LAST_COMMIT="$(inert_git log -1 --pretty='%h %s' 2>/dev/null || echo '(no commits)')"
  fi
else
  GIT_BRANCH="unknown"
  GIT_STATUS="(${GIT_SKIP_REASON})"
  GIT_LAST_COMMIT="unknown"
fi

LARGE_FILES="$(find . -maxdepth 4 -not -path '*/.git/*' -type f -size +1M 2>/dev/null | head -n 20 || true)"
[ -z "$LARGE_FILES" ] && LARGE_FILES="(none over 1MB)"

TODO_HITS="$(grep -rnE 'TODO|FIXME|HACK' --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=vendor --exclude-dir=data . 2>/dev/null | head -n 30 || true)"
[ -z "$TODO_HITS" ] && TODO_HITS="(none)"

if [ "${AUDIT_DRY_RUN:-0}" = "1" ]; then
  cat <<EOF
# ${JOB_NAME} (Dry-Run Report)

## Summary
| Category | Status | Value |
|---|---|---|
| Agent | Info | \`${AGENT_TYPE}\` (\`${AGENT_BIN}\`) |
| Git Branch | Info | \`${GIT_BRANCH}\` |
| Last Commit | Info | \`${GIT_LAST_COMMIT}\` |

## Git Working Tree
\`\`\`text
${GIT_STATUS}
\`\`\`

## Files Over 1MB
\`\`\`text
${LARGE_FILES}
\`\`\`

## TODO / FIXME / HACK (first 30)
\`\`\`text
${TODO_HITS}
\`\`\`
EOF
  if [ -n "${KLIM_CHAIN_ID:-}" ]; then
    case "${KLIM_CHAIN_STEP_INDEX:-}" in ''|*[!0-9]*) STEP_NUM=0 ;; *) STEP_NUM="$KLIM_CHAIN_STEP_INDEX" ;; esac
    case "${KLIM_CHAIN_TOTAL_STEPS:-}" in ''|*[!0-9]*) TOTAL_NUM=0 ;; *) TOTAL_NUM="$KLIM_CHAIN_TOTAL_STEPS" ;; esac
    if [ "$TOTAL_NUM" -gt 0 ] && [ "$STEP_NUM" -ge "$TOTAL_NUM" ]; then CONTINUE="false"; else CONTINUE="true"; fi
    printf '%s\n' '```json klim-handoff' "{\"continue\": $CONTINUE, \"severity\": \"info\", \"summary\": \"Dry-run completed.\", \"next_focus\": [], \"data\": {\"dry_run\": true}}" '```'
  fi
  exit 0
fi

FULL_PROMPT="$(cat <<EOF
${PROMPT_BODY}

---
### Automatically Collected Repository Context
- Job Name: ${JOB_NAME}
- Repository Directory: ${REPO_DIR}
- Branch: ${GIT_BRANCH}
- Last Commit: ${GIT_LAST_COMMIT}

#### Git Status (first 50 lines)
\`\`\`
${GIT_STATUS}
\`\`\`

#### Files Over 1MB (first 20)
\`\`\`
${LARGE_FILES}
\`\`\`

#### TODO / FIXME / HACK Matches (first 30)
\`\`\`
${TODO_HITS}
\`\`\`
EOF
)"

if [ -n "${KLIM_CHAIN_PROMPT_SUFFIX:-}" ]; then
  FULL_PROMPT="${FULL_PROMPT}

${KLIM_CHAIN_PROMPT_SUFFIX}"
fi

# Pure-Bash Shellwords-compatible splitter: no Ruby dependency, so quoted
# flags, paths with spaces, escapes, and multiline inputs behave identically
# with or without Ruby, matching AgentRegistry (Shellwords.split).
split_shellwords() {
  local raw="$1" i=0 len=${#1} ch next tok="" has_token=0 in_single=0 in_double=0
  local ws=$' \t\n\r\f\v'
  while [ "$i" -lt "$len" ]; do
    ch="${raw:i:1}"
    if [ "$in_single" -eq 1 ]; then
      if [ "$ch" = "'" ]; then in_single=0; else tok+="$ch"; fi
    elif [ "$in_double" -eq 1 ]; then
      if [ "$ch" = '"' ]; then
        in_double=0
      elif [ "$ch" = "\\" ] && [ $((i + 1)) -lt "$len" ]; then
        next="${raw:i+1:1}"
        case "$next" in
          '$'|'`'|'"'|"\\"|$'\n')
            # Shellwords drops the backslash and keeps the escaped character.
            tok+="$next"
            i=$((i + 1))
            ;;
          *) tok+="$ch" ;;
        esac
      else
        tok+="$ch"
      fi
    else
      case "$ch" in
        "'") in_single=1; has_token=1 ;;
        '"') in_double=1; has_token=1 ;;
        "\\")
          if [ $((i + 1)) -lt "$len" ]; then
            next="${raw:i+1:1}"
            if [ "$next" = $'\n' ]; then
              # Shellwords keeps backslash + newline outside quotes.
              tok+="$ch$next"
            else
              tok+="$next"
            fi
            i=$((i + 1))
          else
            tok+="$ch"
          fi
          has_token=1
          ;;
        *)
          if [[ "$ws" == *"$ch"* ]]; then
            if [ "$has_token" -eq 1 ] || [ -n "$tok" ]; then
              EXTRA_ARGS+=("$tok")
              tok=""
              has_token=0
            fi
          else
            tok+="$ch"
            has_token=1
          fi
          ;;
      esac
    fi
    i=$((i + 1))
  done
  if [ "$has_token" -eq 1 ] || [ -n "$tok" ]; then
    EXTRA_ARGS+=("$tok")
  fi
  if [ "$in_single" -eq 1 ] || [ "$in_double" -eq 1 ]; then
    printf 'Cannot parse AUDIT_AGENT_ARGS: unbalanced quotes\n' >&2
    return 2
  fi
}

EXTRA_ARGS=()
if [ -n "$AGENT_ARGS_RAW" ]; then
  if ! split_shellwords "$AGENT_ARGS_RAW"; then
    exit 2
  fi
  if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
    for _ea in "${EXTRA_ARGS[@]}"; do
      if [ "$_ea" = "--" ]; then
        printf 'Cannot parse AUDIT_AGENT_ARGS: bare -- is not allowed\n' >&2
        exit 2
      fi
    done
  fi
fi

# Mirrors AgentRegistry.normalize_arg_flags/flag_present?: a token may be a
# long flag with `=value`, an attached short form (`-C/path`), or the leading
# short flag of a combined group (`-yC/path` exposes `-y`, not `-C`).
has_extra_flag() {
  [ "${#EXTRA_ARGS[@]}" -eq 0 ] && return 1
  local flag arg head short
  for arg in "${EXTRA_ARGS[@]}"; do
    head="${arg%%=*}"
    [ -z "$head" ] && continue
    if [[ "$head" == --* ]]; then
      short=""
    elif [[ "$head" =~ ^-[A-Za-z] ]]; then
      short="${head:0:2}"
    else
      continue
    fi
    for flag in "$@"; do
      if [ "$flag" = "$head" ] || { [ -n "$short" ] && [ "$flag" = "$short" ]; }; then
        return 0
      fi
    done
  done
  return 1
}

is_worktree_write_mode() {
  [ "$WORKSPACE_MODE" = "worktree_write" ] || [ "$WORKSPACE_MODE" = "worktree_autonomous" ]
}

case "$AGENT_TYPE" in
  agy)
    CMD=("$AGENT_BIN" "--disable-slash-commands")
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    # Isolation flags go after extras so a last-flag-wins agent cannot be
    # reconfigured by job data: the injected safe default is the final one.
    if is_worktree_write_mode && ! has_extra_flag --mode --dangerously-skip-permissions; then
      CMD+=("--mode" "accept-edits")
    fi
    if ! is_worktree_write_mode; then
      CMD+=("--settings" '{"permissions":{"deny":["write_file(*)"]}}')
    fi
    CMD+=("-p=${FULL_PROMPT}")
    run_agent_cmd
    ;;
  claude)
    CMD=("$AGENT_BIN")
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    if is_worktree_write_mode && ! has_extra_flag --permission-mode --dangerously-skip-permissions; then
      CMD+=("--permission-mode" "acceptEdits")
    fi
    if ! is_worktree_write_mode; then
      CMD+=("--permission-mode" "dontAsk")
    fi
    CMD+=("-p" "--" "$FULL_PROMPT")
    run_agent_cmd
    ;;
  codex)
    CODEX_SANDBOX="read-only"
    is_worktree_write_mode && CODEX_SANDBOX="workspace-write"
    CMD=("$AGENT_BIN" "exec")
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    # In read-only mode the pin is unconditional: a last-flag-wins sandbox
    # override in agent_args must never widen the run.
    if ! is_worktree_write_mode || ! has_extra_flag -s --sandbox --dangerously-bypass-approvals-and-sandbox --yolo; then
      CMD+=("-s" "$CODEX_SANDBOX")
    fi
    if ! has_extra_flag -C --cd; then
      CMD+=("-C" "$PWD")
    fi
    CMD+=("--" "$FULL_PROMPT")
    run_agent_cmd
    ;;
  opencode)
    CMD=("$AGENT_BIN" "run")
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    if ! has_extra_flag --dir; then
      CMD+=("--dir" "$PWD")
    fi
    CMD+=("--" "$FULL_PROMPT")
    run_agent_cmd
    ;;
  gemini)
    CMD=("$AGENT_BIN")
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    if is_worktree_write_mode && ! has_extra_flag --approval-mode --yolo -y; then
      CMD+=("--approval-mode" "auto_edit")
    fi
    if ! is_worktree_write_mode; then
      CMD+=("--approval-mode" "default")
    fi
    CMD+=("-p" "$FULL_PROMPT")
    run_agent_cmd
    ;;
  custom)
    CMD=("$AGENT_BIN")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("$FULL_PROMPT")
    run_agent_cmd
    ;;
  *)
    # Strip control bytes so the value stays one inert diagnostic line.
    # Bidi controls and invalid bytes pass through (accepted residual:
    # this standalone script cannot assume Ruby/LogSanitizer is present,
    # and AUDIT_AGENT_TYPE is the operator's own env, self-spoofing only).
    printf 'Unsupported AUDIT_AGENT_TYPE: %s\n' "$(printf %s "$AGENT_TYPE" | tr -d '[:cntrl:]')" >&2
    exit 2
    ;;
esac

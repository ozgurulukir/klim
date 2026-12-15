#!/usr/bin/env bash
set -euo pipefail

# Klim standard multi-agent runner (used by default inline templates and standalone scripts).
# Environment variables provided by the runner:
#   AUDIT_JOB_ID, AUDIT_JOB_NAME, AUDIT_REPO_DIR, AUDIT_PROMPT, AUDIT_WORKSPACE_MODE,
#   AUDIT_AGENT_TYPE, AUDIT_AGENT_BIN, AUDIT_AGENT_MODEL, AUDIT_AGENT_ARGS, AUDIT_AGY_BIN

AGENT_TYPE="${AUDIT_AGENT_TYPE:-agy}"
AGENT_BIN="${AUDIT_AGENT_BIN:-${AUDIT_AGY_BIN:-agy}}"
AGENT_MODEL="${AUDIT_AGENT_MODEL:-}"
AGENT_ARGS_RAW="${AUDIT_AGENT_ARGS:-}"
WORKSPACE_MODE="${AUDIT_WORKSPACE_MODE:-read_only}"
REPO_DIR="${AUDIT_REPO_DIR:-$(pwd)}"
JOB_NAME="${AUDIT_JOB_NAME:-Repo Job}"
PROMPT_BODY="${AUDIT_PROMPT:-Produce a read-only repository audit report in Markdown.}"

cd "$REPO_DIR"
PWD="$(pwd)"
export PWD
unset OLDPWD INIT_CWD GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_SUPER_PREFIX

GIT_BRANCH="(not a git repository)"
GIT_STATUS="(not a git repository)"
GIT_LAST_COMMIT="(none)"
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  GIT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo 'detached')"
  GIT_STATUS="$(git status --short 2>/dev/null | head -n 50 || true)"
  [ -z "$GIT_STATUS" ] && GIT_STATUS="(clean)"
  GIT_LAST_COMMIT="$(git log -1 --pretty='%h %s' 2>/dev/null || echo '(no commits)')"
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

EXTRA_ARGS=()
if [ -n "$AGENT_ARGS_RAW" ]; then
  read -r -a EXTRA_ARGS <<< "$AGENT_ARGS_RAW"
fi

has_extra_flag() {
  [ "${#EXTRA_ARGS[@]}" -eq 0 ] && return 1
  local flag arg
  for arg in "${EXTRA_ARGS[@]}"; do
    for flag in "$@"; do
      if [ "$arg" = "$flag" ] || [[ "$arg" == "${flag}="* ]]; then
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
    if is_worktree_write_mode && ! has_extra_flag --mode --dangerously-skip-permissions; then
      CMD+=("--mode" "accept-edits")
    fi
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("-p=${FULL_PROMPT}")
    exec "${CMD[@]}"
    ;;
  claude)
    CMD=("$AGENT_BIN")
    if is_worktree_write_mode && ! has_extra_flag --permission-mode --dangerously-skip-permissions; then
      CMD+=("--permission-mode" "acceptEdits")
    fi
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("-p" "--" "$FULL_PROMPT")
    exec "${CMD[@]}"
    ;;
  codex)
    CODEX_SANDBOX="read-only"
    is_worktree_write_mode && CODEX_SANDBOX="workspace-write"
    CMD=("$AGENT_BIN" "exec")
    if ! has_extra_flag -s --sandbox --dangerously-bypass-approvals-and-sandbox --yolo; then
      CMD+=("-s" "$CODEX_SANDBOX")
    fi
    if ! has_extra_flag -C --cd; then
      CMD+=("-C" "$PWD")
    fi
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("--" "$FULL_PROMPT")
    exec "${CMD[@]}"
    ;;
  opencode)
    CMD=("$AGENT_BIN" "run")
    if ! has_extra_flag --dir; then
      CMD+=("--dir" "$PWD")
    fi
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("--" "$FULL_PROMPT")
    exec "${CMD[@]}"
    ;;
  gemini)
    CMD=("$AGENT_BIN")
    if is_worktree_write_mode && ! has_extra_flag --approval-mode --yolo -y; then
      CMD+=("--approval-mode" "auto_edit")
    fi
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("-p" "$FULL_PROMPT")
    exec "${CMD[@]}"
    ;;
  custom)
    CMD=("$AGENT_BIN")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("$FULL_PROMPT")
    exec "${CMD[@]}"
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

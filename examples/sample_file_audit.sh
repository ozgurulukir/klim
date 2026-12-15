#!/usr/bin/env bash
set -euo pipefail

# Sample read-only multi-agent repository audit script for "file" source_type jobs.
# Environment variables provided by the runner:
#   AUDIT_JOB_ID, AUDIT_JOB_NAME, AUDIT_REPO_DIR, AUDIT_PROMPT,
#   AUDIT_AGENT_TYPE, AUDIT_AGENT_BIN, AUDIT_AGENT_MODEL, AUDIT_AGENT_ARGS, AUDIT_AGY_BIN

AGENT_TYPE="${AUDIT_AGENT_TYPE:-agy}"
AGENT_BIN="${AUDIT_AGENT_BIN:-${AUDIT_AGY_BIN:-agy}}"
AGENT_MODEL="${AUDIT_AGENT_MODEL:-}"
AGENT_ARGS_RAW="${AUDIT_AGENT_ARGS:-}"
REPO_DIR="${AUDIT_REPO_DIR:-$(pwd)}"
JOB_NAME="${AUDIT_JOB_NAME:-File Script Repo Audit}"
PROMPT_BODY="${AUDIT_PROMPT:-Run a read-only audit on this repository and produce a Markdown report.}"

cd "$REPO_DIR"

GIT_BRANCH="(no git)"
GIT_STATUS="(no git)"
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  GIT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo 'detached')"
  GIT_STATUS="$(git status --short 2>/dev/null | head -n 40 || true)"
  [ -z "$GIT_STATUS" ] && GIT_STATUS="(clean)"
fi

TODO_COUNT="$(grep -rnE 'TODO|FIXME|HACK' --exclude-dir=.git --exclude-dir=vendor --exclude-dir=node_modules --exclude-dir=data . 2>/dev/null | wc -l | tr -d ' ' || true)"
LARGE_FILES="$(find . -maxdepth 4 -not -path '*/.git/*' -type f -size +1M 2>/dev/null | head -n 15 || true)"
[ -z "$LARGE_FILES" ] && LARGE_FILES="(none)"

if [ "${AUDIT_DRY_RUN:-0}" = "1" ]; then
  cat <<EOF
# ${JOB_NAME} (Dry-Run Report)

## Summary
| Category | Status | Finding Count | Note |
|---|---|---|---|
| Agent | Info | 1 | \`${AGENT_TYPE}\` (\`${AGENT_BIN}\`) |
| Git Branch | Info | 1 | \`${GIT_BRANCH}\` |
| TODO/FIXME/HACK | Check | ${TODO_COUNT} | Automatic scan |

## Git Working Tree
\`\`\`text
${GIT_STATUS}
\`\`\`

## Files Over 1MB
\`\`\`text
${LARGE_FILES}
\`\`\`
EOF
  exit 0
fi

FULL_PROMPT="$(cat <<EOF
${PROMPT_BODY}

---
### Repository Summary
- Job Name: ${JOB_NAME}
- Repository: ${REPO_DIR}
- Branch: ${GIT_BRANCH}
- TODO/FIXME/HACK Count: ${TODO_COUNT}

#### Git Status
\`\`\`
${GIT_STATUS}
\`\`\`

#### Files Over 1MB
\`\`\`
${LARGE_FILES}
\`\`\`
EOF
)"

EXTRA_ARGS=()
if [ -n "$AGENT_ARGS_RAW" ]; then
  read -r -a EXTRA_ARGS <<< "$AGENT_ARGS_RAW"
fi

case "$AGENT_TYPE" in
  agy)
    CMD=("$AGENT_BIN" "--disable-slash-commands")
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("-p=${FULL_PROMPT}")
    exec "${CMD[@]}"
    ;;
  claude)
    CMD=("$AGENT_BIN")
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("-p" "$FULL_PROMPT")
    exec "${CMD[@]}"
    ;;
  codex)
    CMD=("$AGENT_BIN" "exec" "-s" "read-only")
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("$FULL_PROMPT")
    exec "${CMD[@]}"
    ;;
  opencode)
    CMD=("$AGENT_BIN" "run")
    [ -n "$AGENT_MODEL" ] && CMD+=("--model" "$AGENT_MODEL")
    [ "${#EXTRA_ARGS[@]}" -gt 0 ] && CMD+=("${EXTRA_ARGS[@]}")
    CMD+=("$FULL_PROMPT")
    exec "${CMD[@]}"
    ;;
  gemini)
    CMD=("$AGENT_BIN")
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
    # this standalone sample cannot assume Ruby/LogSanitizer is present,
    # and AUDIT_AGENT_TYPE is the operator's own env, self-spoofing only).
    printf 'Unsupported AUDIT_AGENT_TYPE: %s\n' "$(printf %s "$AGENT_TYPE" | tr -d '[:cntrl:]')" >&2
    exit 2
    ;;
esac

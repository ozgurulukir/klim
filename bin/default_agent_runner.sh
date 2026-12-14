#!/usr/bin/env bash
set -euo pipefail

# Klim standart coklu-agent calistiricisi (source_type="prompt" ve varsayilan inline sablonu).
# Runner tarafindan saglanan cevre degiskenleri:
#   AUDIT_JOB_ID, AUDIT_JOB_NAME, AUDIT_REPO_DIR, AUDIT_PROMPT,
#   AUDIT_AGENT_TYPE, AUDIT_AGENT_BIN, AUDIT_AGENT_MODEL, AUDIT_AGENT_ARGS, AUDIT_AGY_BIN

AGENT_TYPE="${AUDIT_AGENT_TYPE:-agy}"
AGENT_BIN="${AUDIT_AGENT_BIN:-${AUDIT_AGY_BIN:-agy}}"
AGENT_MODEL="${AUDIT_AGENT_MODEL:-}"
AGENT_ARGS_RAW="${AUDIT_AGENT_ARGS:-}"
REPO_DIR="${AUDIT_REPO_DIR:-$(pwd)}"
JOB_NAME="${AUDIT_JOB_NAME:-Repo Job}"
PROMPT_BODY="${AUDIT_PROMPT:-Salt-okunur repo denetim raporu uret.}"

cd "$REPO_DIR"

GIT_BRANCH="(git deposu degil)"
GIT_STATUS="(git deposu degil)"
GIT_LAST_COMMIT="(yok)"
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  GIT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo 'detached')"
  GIT_STATUS="$(git status --short 2>/dev/null | head -n 50 || true)"
  [ -z "$GIT_STATUS" ] && GIT_STATUS="(temiz)"
  GIT_LAST_COMMIT="$(git log -1 --pretty='%h %s' 2>/dev/null || echo '(commit yok)')"
fi

LARGE_FILES="$(find . -maxdepth 4 -not -path '*/.git/*' -type f -size +1M 2>/dev/null | head -n 20 || true)"
[ -z "$LARGE_FILES" ] && LARGE_FILES="(1MB uzeri dosya yok)"

TODO_HITS="$(grep -rnE 'TODO|FIXME|HACK' --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=vendor --exclude-dir=data . 2>/dev/null | head -n 30 || true)"
[ -z "$TODO_HITS" ] && TODO_HITS="(bulunmadi)"

if [ "${AUDIT_DRY_RUN:-0}" = "1" ]; then
  cat <<EOF
# ${JOB_NAME} (Dry-Run Raporu)

## Özet Tablosu
| Kategori | Durum | Değer |
|---|---|---|
| Agent | Bilgi | \`${AGENT_TYPE}\` (\`${AGENT_BIN}\`) |
| Git Branch | Bilgi | \`${GIT_BRANCH}\` |
| Son Commit | Bilgi | \`${GIT_LAST_COMMIT}\` |

## Git Çalışma Ağacı
\`\`\`text
${GIT_STATUS}
\`\`\`

## 1MB Üzeri Dosyalar
\`\`\`text
${LARGE_FILES}
\`\`\`

## TODO / FIXME / HACK (ilk 30)
\`\`\`text
${TODO_HITS}
\`\`\`
EOF
  exit 0
fi

FULL_PROMPT="$(cat <<EOF
${PROMPT_BODY}

---
### Otomatik Toplanan Depo Bağlamı
- İş Adı: ${JOB_NAME}
- Depo Dizini: ${REPO_DIR}
- Branch: ${GIT_BRANCH}
- Son Commit: ${GIT_LAST_COMMIT}

#### Git Status (ilk 50 satır)
\`\`\`
${GIT_STATUS}
\`\`\`

#### 1MB Üzeri Dosyalar (ilk 20)
\`\`\`
${LARGE_FILES}
\`\`\`

#### TODO / FIXME / HACK Eşleşmeleri (ilk 30)
\`\`\`
${TODO_HITS}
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
    echo "Desteklenmeyen AUDIT_AGENT_TYPE: ${AGENT_TYPE}" >&2
    exit 2
    ;;
esac

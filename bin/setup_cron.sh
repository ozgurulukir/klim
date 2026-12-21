#!/usr/bin/env bash
set -euo pipefail

# User-level crontab helper for Klim.
# Never touches /etc/crontab or any root/system files; operates strictly on the current user's crontab.
# All rendering/install logic lives in AuditManager::Scheduler (Ruby), which
# is the single source of truth for managed blocks across every platform.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

RUBY_BIN="$(command -v ruby || true)"
if [ -z "$RUBY_BIN" ]; then
  echo "Error: ruby was not found in PATH." >&2
  exit 1
fi

MODE="preview"
AUTO_YES="false"

for arg in "$@"; do
  case "$arg" in
    --preview) MODE="preview" ;;
    --install) MODE="install" ;;
    --remove)  MODE="remove" ;;
    --yes|-y)  AUTO_YES="true" ;;
    --help|-h)
      cat <<USAGE
Usage: $0 [--preview | --install [--yes] | --remove]

Options:
  --preview  (default) Print the managed block to be added to the user crontab.
  --install  Install or update the managed block in the current user's crontab (with confirmation).
  --yes, -y  Skip interactive confirmation during --install.
  --remove   Remove only the Klim managed block from the user crontab.
USAGE
      exit 0
      ;;
    *)
      # Sanitize through Ruby's LogSanitizer for parity with the CLI sinks
      # (whole ESC sequences, CRLF/tab collapse, bidi controls, invalid
      # UTF-8, truncation). Ruby is guaranteed present here: the PATH
      # check above exits before arg parsing when it is missing.
      sanitized_arg="$(printf %s "$arg" | "$RUBY_BIN" -I"$PROJECT_DIR/lib" -raudit_manager/log_sanitizer -e 'print AuditManager::LogSanitizer.sanitize_message(STDIN.read)' 2>/dev/null || printf %s "$arg" | tr -d '[:cntrl:]')"
      printf 'Unknown option: %s\n' "$sanitized_arg" >&2
      exit 2
      ;;
  esac
done

if [ "$MODE" = "remove" ]; then
  "$RUBY_BIN" -I"$PROJECT_DIR/lib" -raudit_manager -e '
    result = AuditManager::Scheduler.new(AuditManager::Config.new(root_dir: ARGV[0]), os: :linux).remove!
    warn result[:stderr].to_s unless result[:stderr].to_s.strip.empty?
    puts result[:stdout].to_s.empty? ? "Removed Klim managed block from user crontab." : result[:stdout]
    exit(result[:ok] ? 0 : 1)
  ' "$PROJECT_DIR"
  exit $?
fi

# Preview from the Ruby scheduler first: it validates ids, env values,
# marker balance and crontab read failures before any write is attempted.
PREVIEW="$("$RUBY_BIN" -I"$PROJECT_DIR/lib" -raudit_manager -e '
  result = AuditManager::Scheduler.new(AuditManager::Config.new(root_dir: ARGV[0]), os: :linux).preview
  warn result[:stderr].to_s unless result[:stderr].to_s.strip.empty?
  print result[:stdout]
  exit(result[:ok] ? 0 : 1)
' "$PROJECT_DIR")" || {
  echo "Error: cannot render a safe crontab preview; crontab was not modified." >&2
  exit 1
}

if [ "$MODE" = "preview" ]; then
  echo "=== User Crontab Preview (not applied) ==="
  echo "$PREVIEW"
  echo ""
  echo "To apply: $0 --install"
  exit 0
fi

if ! command -v crontab >/dev/null 2>&1; then
  echo "Error: crontab command not found on this system." >&2
  exit 1
fi

echo "=== Block to Install in User Crontab ==="
echo "$PREVIEW"
echo ""

if [ "$AUTO_YES" != "true" ]; then
  read -r -p "Install into current user (${USER:-$(id -un)}) crontab? [y/N]: " answer
  case "$answer" in
    y|Y|yes|YES) ;;
    *)
      echo "Cancelled. Crontab was not modified."
      exit 0
      ;;
  esac
fi

"$RUBY_BIN" -I"$PROJECT_DIR/lib" -raudit_manager -e '
  result = AuditManager::Scheduler.new(AuditManager::Config.new(root_dir: ARGV[0]), os: :linux).install!
  warn result[:stderr].to_s unless result[:stderr].to_s.strip.empty?
  print result[:stdout].to_s.empty? ? "Updated user crontab.\n" : result[:stdout]
  exit(result[:ok] ? 0 : 1)
' "$PROJECT_DIR"

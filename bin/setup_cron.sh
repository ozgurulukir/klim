#!/usr/bin/env bash
set -euo pipefail

# User-level crontab helper for Klim.
# Never touches /etc/crontab or any root/system files; operates strictly on the current user's crontab.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DATA_DIR="${KLIM_DATA_DIR:-${AUDIT_DATA_DIR:-$PROJECT_DIR/data}}"
JOBS_FILE="$DATA_DIR/jobs.json"
LOG_FILE="$DATA_DIR/logs/cron.log"

RUBY_BIN="$(command -v ruby || true)"
BUNDLE_BIN="$(command -v bundle || true)"
AGY_BIN="$(command -v agy || true)"

if [ -z "$RUBY_BIN" ] || [ -z "$BUNDLE_BIN" ]; then
  echo "Error: ruby or bundle was not found in PATH." >&2
  exit 1
fi

RUBY_DIR="$(dirname "$RUBY_BIN")"
BUNDLE_DIR="$(dirname "$BUNDLE_BIN")"
AGY_DIR=""
[ -n "$AGY_BIN" ] && AGY_DIR="$(dirname "$AGY_BIN")"

CRON_PATH=""
for dir in "$RUBY_DIR" "$BUNDLE_DIR" "$AGY_DIR" "$HOME/.local/bin" "/usr/local/bin" "/usr/bin" "/bin"; do
  [ -z "$dir" ] && continue
  if [[ ":$CRON_PATH:" != *":$dir:"* ]]; then
    CRON_PATH="${CRON_PATH:+$CRON_PATH:}$dir"
  fi
done

BEGIN_MARKER="# BEGIN KLIM MANAGED BLOCK"
END_MARKER="# END KLIM MANAGED BLOCK"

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
      # check above exits before arg parsing when it is missing. If the
      # sanitizer cannot be loaded (e.g. this script copied standalone
      # without lib/), fall back to stripping control bytes; that keeps
      # the one-inert-line property but leaves bidi/invalid-byte residue
      # (accepted: $arg is the operator's own argv, self-spoofing only).
      sanitized_arg="$(printf %s "$arg" | "$RUBY_BIN" -I"$PROJECT_DIR/lib" -raudit_manager/log_sanitizer -e 'print AuditManager::LogSanitizer.sanitize_message(STDIN.read)' 2>/dev/null || printf %s "$arg" | tr -d '[:cntrl:]')"
      printf 'Unknown option: %s\n' "$sanitized_arg" >&2
      exit 2
      ;;
  esac
done

mkdir -p "$DATA_DIR/logs"

generate_block() {
  echo "$BEGIN_MARKER"
  echo "HOME=$HOME"
  echo "PATH=$CRON_PATH"
  echo "RUBY_BIN=$RUBY_BIN"
  echo "BUNDLE_BIN=$BUNDLE_BIN"

  if [ -f "$JOBS_FILE" ]; then
    "$RUBY_BIN" -rjson -e '
      jobs = JSON.parse(File.read(ARGV[0]))
      project_dir = ARGV[1]
      bundle_bin = ARGV[2]
      ruby_bin = ARGV[3]
      log_file = ARGV[4]

      enabled = jobs.select { |j| j["enabled"] == true }
      if enabled.empty?
        puts "# No enabled jobs; sample batch run entry:"
        puts "0 2 * * * cd #{project_dir} && #{bundle_bin} exec #{ruby_bin} #{project_dir}/bin/runner.rb >> #{log_file} 2>&1"
      else
        enabled.each do |j|
          # Stored cron_expr/name are hand-editable jobs.json data and
          # must never reach the crontab raw: a newline would inject
          # extra cron lines. Emit only five validated cron fields
          # (mirrors Scheduler#validated_cron_expr), else the default.
          parts = j["cron_expr"].to_s.strip.split(/\s+/)
          expr = if parts.size == 5 && parts.all? { |f| f.match?(/\A[\d*\/,\-A-Za-z]+\z/) }
                   parts.join(" ")
                 else
                   "0 2 * * *"
                 end
          id = j["id"].to_s.gsub(/[^a-zA-Z0-9_-]/, "")
          # Single-line comment: collapse whitespace runs (incl. CR/LF/tab
          # and U+2028/U+2029) to one space, strip remaining controls and
          # bidi controls (mirrors LogSanitizer::BIDI_CONTROLS).
          name = j["name"].to_s.gsub(/[\s\p{Cc}\u2028\u2029]+/, " ").gsub(/[\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069\uFEFF]/, "").strip
          puts "# #{name} (#{id})"
          puts "#{expr} cd #{project_dir} && #{bundle_bin} exec #{ruby_bin} #{project_dir}/bin/runner.rb #{id} >> #{log_file} 2>&1"
        end
      end
    ' "$JOBS_FILE" "$PROJECT_DIR" "$BUNDLE_BIN" "$RUBY_BIN" "$LOG_FILE"
  else
    echo "# Default batch run (jobs.json does not exist yet)"
    echo "0 2 * * * cd $PROJECT_DIR && $BUNDLE_BIN exec $RUBY_BIN $PROJECT_DIR/bin/runner.rb >> $LOG_FILE 2>&1"
  fi

  echo "$END_MARKER"
}

strip_existing_block() {
  awk -v start="$BEGIN_MARKER" -v end="$END_MARKER" '
    $0 == start { skip = 1; next }
    $0 == end   { skip = 0; next }
    !skip       { print }
  '
}

BLOCK="$(generate_block)"

if [ "$MODE" = "preview" ]; then
  echo "=== User Crontab Preview (not applied) ==="
  echo "$BLOCK"
  echo ""
  echo "To apply: $0 --install"
  exit 0
fi

if ! command -v crontab >/dev/null 2>&1; then
  echo "Error: crontab command not found on this system." >&2
  exit 1
fi

CURRENT_CRON="$(crontab -l 2>/dev/null || true)"
CLEANED_CRON="$(printf '%s\n' "$CURRENT_CRON" | strip_existing_block)"

if [ "$MODE" = "remove" ]; then
  printf '%s\n' "$CLEANED_CRON" | sed '/^[[:space:]]*$/N;/^\n$/D' | crontab -
  echo "Removed Klim managed block from user crontab."
  exit 0
fi

echo "=== Block to Install in User Crontab ==="
echo "$BLOCK"
echo ""

if [ "$AUTO_YES" != "true" ]; then
  read -r -p "Install into current user ($USER) crontab? [y/N]: " answer
  case "$answer" in
    y|Y|yes|YES) ;;
    *)
      echo "Cancelled. Crontab was not modified."
      exit 0
      ;;
  esac
fi

{
  if [ -n "$(printf '%s' "$CLEANED_CRON" | tr -d '[:space:]')" ]; then
    printf '%s\n\n' "$CLEANED_CRON"
  fi
  printf '%s\n' "$BLOCK"
} | crontab -

echo "Updated user ($USER) crontab."
echo "Verify with: crontab -l"

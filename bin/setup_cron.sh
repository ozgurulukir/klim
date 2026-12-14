#!/usr/bin/env bash
set -euo pipefail

# User-level crontab helper for AGY Multi-Repo Audit Manager.
# Never touches /etc/crontab or any root/system files; operates strictly on the current user's crontab.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DATA_DIR="${AUDIT_DATA_DIR:-$PROJECT_DIR/data}"
JOBS_FILE="$DATA_DIR/jobs.json"
LOG_FILE="$DATA_DIR/logs/cron.log"

RUBY_BIN="$(command -v ruby || true)"
BUNDLE_BIN="$(command -v bundle || true)"
AGY_BIN="$(command -v agy || true)"

if [ -z "$RUBY_BIN" ] || [ -z "$BUNDLE_BIN" ]; then
  echo "Hata: ruby veya bundle PATH icinde bulunamadi." >&2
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

BEGIN_MARKER="# BEGIN AGY-AUDIT-MANAGER ($PROJECT_DIR)"
END_MARKER="# END AGY-AUDIT-MANAGER ($PROJECT_DIR)"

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
Kullanim: $0 [--preview | --install [--yes] | --remove]

Secenekler:
  --preview  (varsayilan) Kullanici crontab'ina eklenecek blok satirlarini gosterir.
  --install  Onay alarak mevcut kullanicinin crontab'ina (crontab -) ekler/gunceller.
  --yes, -y  --install sirasinda etkilesimli onay sormadan uygular.
  --remove   Sadece bu projeye ait AGY-AUDIT-MANAGER blogunu kullanici crontab'indan kaldirir.
USAGE
      exit 0
      ;;
    *)
      echo "Bilinmeyen parametre: $arg" >&2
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
        puts "# Aktif is yok; ornek toplu kosum satiri:"
        puts "0 2 * * * cd #{project_dir} && #{bundle_bin} exec #{ruby_bin} #{project_dir}/bin/runner.rb >> #{log_file} 2>&1"
      else
        enabled.each do |j|
          expr = j["cron_expr"].to_s.strip
          expr = "0 2 * * *" if expr.empty?
          id = j["id"].to_s.gsub(/[^a-zA-Z0-9_-]/, "")
          puts "# #{j["name"]} (#{id})"
          puts "#{expr} cd #{project_dir} && #{bundle_bin} exec #{ruby_bin} #{project_dir}/bin/runner.rb #{id} >> #{log_file} 2>&1"
        end
      end
    ' "$JOBS_FILE" "$PROJECT_DIR" "$BUNDLE_BIN" "$RUBY_BIN" "$LOG_FILE"
  else
    echo "# Varsayilan toplu denetim (jobs.json henuz olusturulmadi)"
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
  echo "=== Kullanici Crontab Onizlemesi (henuz uygulanmadi) ==="
  echo "$BLOCK"
  echo ""
  echo "Uygulamak icin: $0 --install"
  exit 0
fi

if ! command -v crontab >/dev/null 2>&1; then
  echo "Hata: crontab komutu sistemde bulunamadi." >&2
  exit 1
fi

CURRENT_CRON="$(crontab -l 2>/dev/null || true)"
CLEANED_CRON="$(printf '%s\n' "$CURRENT_CRON" | strip_existing_block)"

if [ "$MODE" = "remove" ]; then
  printf '%s\n' "$CLEANED_CRON" | sed '/^[[:space:]]*$/N;/^\n$/D' | crontab -
  echo "AGY-AUDIT-MANAGER blogu kullanici crontab'indan kaldirildi."
  exit 0
fi

echo "=== Kullanici Crontab'ina Eklenecek Blok ==="
echo "$BLOCK"
echo ""

if [ "$AUTO_YES" != "true" ]; then
  read -r -p "Mevcut kullanicinin ($USER) crontab'ina eklensin mi? [e/H]: " answer
  case "$answer" in
    e|E|y|Y|evet|yes) ;;
    *)
      echo "Iptal edildi. Crontab degistirilmedi."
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

echo "Basarili: Kullanici ($USER) crontab'i guncellendi."
echo "Dogrulamak icin: crontab -l"

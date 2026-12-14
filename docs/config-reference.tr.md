# Yapılandırma referansı

[English](config-reference.md) | Türkçe

Bu belge, Klim'in okuduğu tüm ortam değişkenlerini, betiklere aktarılan değişkenleri ve kullanıcı veri dizini düzenini listeler.

## Uygulama ortam değişkenleri

Klim standart işletim sistemi ortam değişkenlerini doğrudan okur (`.env` otomatik yüklenmez; böylece başka bir projenin dizininde `klim` çalıştırıldığında o projenin `.env` dosyası sızmaz).

```bash
# Linux / macOS (bash, zsh)
export KLIM_LANG=tr
export KLIM_DATA_DIR="$HOME/.local/share/klim"
```

```powershell
# Windows (PowerShell)
$env:KLIM_LANG = "tr"
$env:KLIM_DATA_DIR = "$env:LOCALAPPDATA\klim"
```

| Değişken | Varsayılan | Kaynak | Kullanım |
|---|---|---|---|
| `KLIM_DATA_DIR` (veya `AUDIT_DATA_DIR`) | Linux: `$XDG_DATA_HOME/klim` (`~/.local/share/klim`), macOS: `~/Library/Application Support/klim`, Windows: `%LOCALAPPDATA%\klim` | `lib/audit_manager/platform.rb`, `lib/audit_manager/config.rb` | Tüm çalışma verisinin (`jobs.json`, `prompts.json`, `scripts/`, `reports/`, `locks/`, `logs/`, `history.jsonl`) saklandığı kullanıcı veri dizini. |
| `AUDIT_UI_HOST` | `127.0.0.1` | `bin/ui.rb` | Dashboard Puma sunucusunun dinleyeceği arayüz adresi. |
| `AUDIT_UI_PORT` | `4567` | `bin/ui.rb` | Dashboard Puma sunucusunun dinleyeceği port (tam sayı). |
| `AUDIT_DEFAULT_AGENT_TYPE` | `agy` | `lib/audit_manager/config.rb` | Yeni işlerde varsayılan headless agent sağlayıcısı (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`). |
| `AUDIT_DEFAULT_AGENT_BIN` (eski: `AUDIT_DEFAULT_AGY_BIN`) | sağlayıcı varsayılanı | `lib/audit_manager/config.rb` | Boş `agent_bin` alanında kullanılan varsayılan agent CLI yolu. |
| `AUDIT_DRY_RUN` | `0` | `lib/audit_manager/runner.rb`, `examples/sample_file_audit.sh` | `1` olduğunda harici agent CLI çağırmadan hızlı bir özet Markdown raporu üretir. |

## Runner tarafından betiklere aktarılan değişkenler

`Runner#run_script`, her `inline` veya `file` betiğini aşağıdaki ortam değişkenleriyle `repo_dir` dizininde çalıştırır (`lib/audit_manager/runner.rb`):

| Değişken | Kaynak alan | Açıklama |
|---|---|---|
| `AUDIT_JOB_ID` | `job["id"]` | Çalıştırılan işin benzersiz kimliği. |
| `AUDIT_JOB_NAME` | `job["name"]` | İşin okunabilir adı. |
| `AUDIT_REPO_DIR` | `job["repo_dir"]` | Hedef yerel depo dizininin mutlak yolu. |
| `AUDIT_AGENT_TYPE` | `job["agent_type"]` | Kullanılacak headless agent sağlayıcısı. |
| `AUDIT_AGENT_BIN` (eski: `AUDIT_AGY_BIN`) | `job["agent_bin"]` veya sağlayıcı varsayılanı | Kullanılacak headless agent CLI yolu veya adı. |
| `AUDIT_PROMPT` | `job["audit_prompt"]` | İş için tanımlı denetim prompt metni. |

## Sabit varsayılanlar

Source: `lib/audit_manager/config.rb`

| Sabit | Değer | Açıklama |
|---|---|---|
| `DEFAULT_TIMEOUT_SEC` | `300` | Yeni iş formunda varsayılan zaman aşımı (saniye). |
| `DEFAULT_CRON_EXPR` | `0 2 * * *` | Boş bırakılan `cron_expr` alanının varsayılan zamanlaması. |

## `data/` dizin düzeni

Tüm dosya yolları `AuditManager::Config` tarafından tek yerden tanımlanır ve ilk çalıştırmada oluşturulur:

| Yol | Tür | İçerik |
|---|---|---|
| `data/jobs.json` | JSON dizisi | Kayıtlı tüm denetim işleri ([Job şeması](api-and-data-contracts.md#job)). |
| `data/scripts/<job_id>.sh` | Çalıştırılabilir Bash (`0755`) | `source_type: "inline"` işlerin saklanan betikleri. |
| `data/reports/audit-<job_id>-YYYYMMDD-HHMMSS.md` | Markdown | Tarihli denetim raporu. |
| `data/reports/audit-<job_id>-YYYYMMDD-HHMMSS.err.log` | Düz metin | Betik `stderr` çıktısı (yalnızca boş değilse oluşturulur). |
| `data/reports/latest-<job_id>.md` | Symlink | İlgili işin en son üretilen `.md` raporuna işaret eden bağlantı. |
| `data/locks/<job_id>.lock` | Lock dosyası | İş bazlı `flock` (`LOCK_EX \| LOCK_NB`) çakışma kilidi. |
| `data/locks/_jobs_store.lock` | Lock dosyası | `data/jobs.json` yazımlarını seri hale getiren kilit. |
| `data/logs/ui-spawn.log` | Log dosyası | UI üzerinden `Process.spawn` ile tetiklenen koşumların stdout/stderr kaydı. |
| `data/logs/cron.log` | Log dosyası | `bin/setup_cron.sh` tarafından kurulan cron satırlarının çıktı kaydı. |
| `data/history.jsonl` | JSON Lines | Her koşum için tek satır [HistoryRecord](api-and-data-contracts.md#historyrecord). |

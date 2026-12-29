---
title: Yapılandırma
description: Ortam değişkenleri, betik değişkenleri, sabit varsayılanlar ve kullanıcı veri dizini düzeni.
category: Referans
order: 5
lang: tr
kind: doc
source_doc: docs/config-reference.tr.md
---
# Yapılandırma referansı

## Uygulama ortam değişkenleri

Klim standart işletim sistemi ortam değişkenlerini doğrudan okur (`.env` otomatik yüklenmez; böylece başka bir projenin `.env` dosyası sızmaz).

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

| Değişken | Varsayılan | Kullanım |
|---|---|---|
| `KLIM_DATA_DIR` | Linux: `~/.local/share/klim`, macOS: `~/Library/Application Support/klim`, Windows: `%LOCALAPPDATA%\klim` | Tüm çalışma verisinin saklandığı kullanıcı veri dizini. |
| `AUDIT_DATA_DIR` | `KLIM_DATA_DIR` ile aynı | Eski ad; yalnızca `KLIM_DATA_DIR` boşsa kullanılır. |
| `KLIM_LANG` | `en` | Varsayılan dil (`en` veya `tr`). |
| `KLIM_UI_HOST` (alias: `AUDIT_UI_HOST`) | `127.0.0.1` | Dashboard Puma sunucusunun dinleyeceği arayüz adresi. |
| `KLIM_UI_PORT` (alias: `AUDIT_UI_PORT`) | `4567` | Dashboard Puma sunucusunun dinleyeceği port. |
| `AUDIT_DEFAULT_AGENT_TYPE` | `agy` | Yeni işlerde varsayılan headless agent sağlayıcısı. |
| `AUDIT_DEFAULT_AGENT_BIN` | sağlayıcı varsayılanı | Varsayılan agent CLI yolu. **Yalnızca güvenilir girdi:** tek bir çalıştırılabilir ad veya güvenilir bir kök altındaki mutlak yol olmalıdır. |
| `AUDIT_DRY_RUN` | `0` | `1` olduğunda harici agent CLI çağırmadan, worktree açmadan ve özel betik çalıştırmadan güvenli özet raporu üretir. |
| `KLIM_NO_UPDATE_CHECK` | tanımlı değil | `1` olduğunda RubyGems güncelleme kontrollerini kapatır. |
| `KLIM_INLINE_REPORT_MAX_BYTES` | `16384` | Agent prompt'una eklenen `context_report_path` rapor gövdesini sınırlar. |
| `KLIM_DRAFT_TIMEOUT_SEC` | `120` | Salt-okunur AI form taslağı oluşturma zaman aşımı (`1..86400`). |
| `KLIM_COMMIT_USER_NAME` / `KLIM_COMMIT_USER_EMAIL` | tanımlı değil | Yalnızca Klim'in worktree finalize commit'inde kullanılan opsiyonel commit kimliği sabitleme. |
| `KLIM_NO_COMMIT_TRAILERS` | tanımlı değil | `1` olduğunda worktree agent prompt'una `Co-Authored-By:` / `Signed-off-by:` trailer yasağı ekler. |
| `KLIM_REQUIRE_CLEAN_REPO` | tanımlı değil (yalnızca uyarı) | Worktree koşumları için opt-in güvenlikle ilgili ayar: varsayılan olarak kirli çalışma ağacı, varsayılan dal dışındaki dal veya güvenilir dal saptanamayan detached HEAD / bilinmeyen dal için uyarı verir (chain ya da `base_ref` geçersiz kılması yoksa worktree tabanı varsayılan dala ya da `HEAD`'e düşebilir). `1` olduğunda worktree kesilmek yerine koşumu reddeder ve düzeltme ipucu içeren `error` kaydı yazar; temiz detached HEAD istisna değildir (varsayılan dalı checkout edin veya `KLIM_REQUIRE_CLEAN_REPO=0` ayarlayın). `klim run --require-clean` / `klim chains run --require-clean` ile de etkinleştirilir. Dry-run'da yok sayılır. |

## Runner tarafından betiklere aktarılan değişkenler

`inline` veya `file` betikleri çalıştırılırken `cwd` olarak `repo_dir` ayarlanır ve şu değişkenler aktarılır:

| Değişken | Kaynak | Açıklama |
|---|---|---|
| `AUDIT_JOB_ID`, `AUDIT_JOB_NAME` | `job` | İş kimliği ve görünen ad |
| `AUDIT_REPO_DIR` | `job["repo_dir"]` | Hedef yerel depo dizininin mutlak yolu |
| `AUDIT_AGENT_TYPE`, `AUDIT_AGENT_BIN`, `AUDIT_AGENT_MODEL`, `AUDIT_AGENT_ARGS` | `job` | Sağlayıcı, binary yolu, model ve ek bayraklar |
| `AUDIT_PROMPT` | `job["audit_prompt"]` | İş için tanımlı prompt metni |
| `KLIM_CHAIN_ID`, `KLIM_CHAIN_RUN_ID`, `KLIM_CHAIN_STEP_INDEX`, `KLIM_CHAIN_TOTAL_STEPS` | `ChainRunner` | Yalnızca zincir içinde çalışırken ayarlanır |
| `KLIM_CHAIN_INPUT_FILE`, `KLIM_PREV_JOB_ID`, `KLIM_PREV_STATUS`, `KLIM_PREV_REPORT_FILE`, `KLIM_PREV_HANDOFF_FILE`, `KLIM_PREV_WORKTREE_BRANCH` | `ChainRunner` | Önceki zincir adımının girdi/çıktı yapıları |
| `AUDIT_WORKSPACE_MODE`, `AUDIT_WORKTREE_DIR`, `AUDIT_WORKTREE_BRANCH`, `AUDIT_SOURCE_REPO_DIR`, `AUDIT_BASE_REF` | `Runner` | Çalışma alanı ve worktree meta verileri |
| `KLIM_CHAIN_PROMPT_SUFFIX` | `ChainRunner` | Önceki adım bağlamı ve `klim-handoff` sözleşmesi |

## Sabit varsayılanlar

Kaynak: `lib/audit_manager/config.rb`

| Sabit | Değer | Amaç |
|---|---|---|
| `DEFAULT_TIMEOUT_SEC` | `300` | Varsayılan iş zaman aşımı (saniye, `1..86400`). |
| `DEFAULT_CRON_EXPR` | `0 2 * * *` | Boş bırakılan `cron_expr` varsayılanı. |
| `DEFAULT_AGENT_TYPE` | `agy` | Varsayılan agent sağlayıcısı. |
| `DEFAULT_WORKSPACE_MODE` | `read_only` | Güvenli varsayılan mod. |
| `DEFAULT_SOURCE_TYPE` | `prompt` | Varsayılan çalıştırma modu (betiksiz Ruby). |
| `DEFAULT_HANDOFF_MODE` | `best_effort` | Varsayılan handoff doğrulama modu. |
| `DEFAULT_JOB_ENABLED` | `false` | Yeni işler açıkça etkinleştirilene kadar duraklatılmıştır. |
| `DEFAULT_CHAIN_ENABLED` | `true` | Zincirler duraklatılmadıkça etkindir. |
| `DEFAULT_CHAIN_STOP_ON_ERROR` | `true` | Zincirler başarısız adımda durur. |
| `DEFAULT_INLINE_REPORT_MAX_BYTES` | `16384` | Satır içine alınan rapor sınırı. |
| `DEFAULT_DRAFT_TIMEOUT_SEC` | `120` | AI form taslağı zaman aşımı. |

## Kullanıcı veri dizini düzeni (`<data_dir>`)

| Yol | İçerik |
|---|---|
| `<data_dir>/jobs.json` | Kayıtlı tüm işler |
| `<data_dir>/prompts.json` | Yeniden kullanılabilir prompt kütüphanesi |
| `<data_dir>/chains.json` | Lineer iş zinciri tanımları |
| `<data_dir>/chains/<id>/latest.json` | Son `chain_run_id` göstergesi |
| `<data_dir>/chains/<id>/runs/<run_id>/manifest.json` | Zincir koşum özeti ve adım durumları |
| `<data_dir>/chains/<id>/runs/<run_id>/step-NN-<job_id>/{input.json,handoff.json}` | Adım girdi bağlamı ve ayrıştırılmış `klim-handoff` JSON'u |
| `<data_dir>/worktrees/` | Geçici Git worktree'leri (koşumdan sonra otomatik temizlenir) |
| `<data_dir>/worktree_meta/<kısa-dizin>.json` | Worktree manifesti (arama ve `klim gc` için) |
| `<data_dir>/scripts/*.sh` (`.ps1`) | Kütüphane betikleri |
| `<data_dir>/scripts/inline/<job_id>.sh` (`.ps1`) | `inline` iş betikleri |
| `<data_dir>/reports/audit-<job_id>-YYYYMMDD-HHMMSS.md` | Tarihli Markdown raporları |
| `<data_dir>/reports/audit-<job_id>-YYYYMMDD-HHMMSS.err.log` | `stderr` çıktısı (yalnızca boş değilse) |
| `<data_dir>/reports/latest-<job_id>.md` | Son rapora işaret eden symlink (Windows'ta kopya) |
| `<data_dir>/locks/<job_id>.lock`, `chain-<chain_id>.lock` | Non-blocking `flock` koşum kilitleri |
| `<data_dir>/locks/_worktree_gc.lock` | `klim gc` serileştirme kilidi |
| `<data_dir>/logs/ui-spawn.log`, `cron.log` | Arka plan UI ve zamanlanmış görev logları |
| `<data_dir>/history.jsonl` | Append-only koşum geçmişi |
| `<data_dir>/update_check.json` | 24 saatlik RubyGems sürüm kontrol önbelleği |

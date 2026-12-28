---
title: CLI ve API Referansı
description: CLI komutları, JSON/NDJSON kontratları, çıkış kodları, HTTP uç noktaları ve veri şemaları.
category: Referans
order: 4
lang: tr
kind: doc
source_doc: docs/api-and-data-contracts.tr.md
---
# CLI ve API Referansı

Bu belge, Klim'in CLI komutlarını, çıkış kodlarını, HTTP uç noktalarını ve dosya tabanlı JSON/JSONL şemalarını tanımlar.

## CLI Komutları

Global seçenek: `--lang <en|tr>` (veya `KLIM_LANG=en|tr`). Varsayılan dil kanonik İngilizcedir (`en`).

| Komut | Amaç | Önemli Seçenekler |
|---|---|---|
| `klim run [JOB_ID]` | Tek bir işi veya tüm aktif işleri çalıştır | `--all`, `--dry-run`, `--json` |
| `klim status` | Özet metrikleri ve aktif veri dizinini göster | `--json` |
| `klim doctor` | OS, Ruby, veri dizini, Git, zamanlayıcı ve agent durumunu kontrol et | `--json`, `--no-update-check` |
| `klim jobs <action>` | İş yönetimi (`list`, `show`, `create`, `update`, `delete`, `enable`, `disable`) | `--id`, `--name`, `--repo`, `--agent`, `--prompt-id`, `--source`, `--workspace`, `--base-ref`, `--confirm-workspace-mode`, `--dry-run`, `--json` |
| `klim chains <action>` | Lineer iş zincirlerini yönetme ve çalıştırma (`list`, `show`, `create`, `update`, `delete`, `enable`, `disable`, `run`, `runs`) | `--id`, `--name`, `--steps`, `--cron`, `--handoff`, `--stop-on-error`, `--continue-on-error`, `--dry-run`, `--json` |
| `klim prompts <action>` | Yeniden kullanılabilir prompt yönetimi (`list`, `show`, `create`, `update`, `delete`) | `--id`, `--title`, `--content`, `--file`, `--dry-run`, `--json` |
| `klim agents` | Desteklenen headless agent'ları ve yerel kurulum durumlarını listele | `--json` |
| `klim history` | Koşum geçmişini incele | `--job`, `--status`, `--limit`, `--json` |
| `klim reports [JOB_ID]` | Son rapor içeriğini yazdır veya rapor yollarını listele | `--path` |
| `klim schedule <action>` (alias: `cron`) | Kullanıcı seviyesi zamanlayıcı yönetimi (`preview`, `install`, `remove`, `status`) | Yok |
| `klim gc` | Aktif kilitli koşumlara dokunmadan bayat geçici worktree'leri temizle | `--dry-run`, `--json` |
| `klim ui` | İsteğe bağlı yerel Web UI'yi başlat | `--host`, `--port` |
| `klim completion <shell>` | Kabuk tamamlama betiğini yazdır | `bash`, `zsh`, `fish`, `pwsh` |
| `klim version` | Sürümü yazdır veya RubyGems'de yeni sürüm kontrolü yap | `--check`, `--json` |

### JSON Çıktı Kontratları

- `klim run --json` **NDJSON** üretir: çalıştırılan her iş için tek satırda tek kompakt JSON nesnesi; çalıştırılacak iş yoksa stdout boş kalır.
- Diğer tüm `--json` komutları tek bir biçimlendirilmiş JSON değeri üretir: tek kayıt komutlarında nesne, liste komutlarında dizi (boşsa `[]`).
- `--json`, `jobs`, `chains` ve `prompts` komutlarının `delete`, `enable` ve `disable` dahil tüm eylemleri tarafından kabul edilir.

### Çıkış Kodları

- `0`: Komut başarılı veya çalıştırılan tüm işler `ok` / `skipped_locked` durumunda bitti.
- `1`: Bir veya daha fazla iş/zincir `error` ya da `timeout` ile bitti, zamanlayıcı komutu başarısız oldu, veri dizini yazılabilir değil, `klim gc` temizlik hatası verdi veya `klim chains runs` kayıt bulamadı.
- `2`: Bilinmeyen komut, geçersiz bayrak, desteklenmeyen kabuk veya `ValidationError`.

### CLI Argüman Doğrulaması

- `--version` / `-v` yalnızca global seçenektir; alt komutlar `2` çıkış koduyla reddeder.
- Sayısal seçenekler (`--timeout`, `--limit`, `--port`) yalnızca onluk basamak kabul eder (taban 10).
- `--prompt-id` ve `--prompt` birlikte kullanılamaz.
- `klim jobs|chains|prompts update <id>` kaydedilmiş bir kaydı yerinde düzenler: verilmeyen bayraklar korunur, `--dry-run` yazmadan önizler ve çalışma alanı modu yükseltmesi `--confirm-workspace-mode` gerektirir.

## HTTP Uç Noktaları (`klim ui`, varsayılan `http://127.0.0.1:4567`)

| Method | Path | Amaç |
|---|---|---|
| `GET` | `/` | Dashboard özeti, iş tablosu, canlı durum, filtrelenebilir koşumlar |
| `GET` | `/lang/:locale` | `klim_lang` çerezi ile arayüz dilini değiştir (`en` veya `tr`) |
| `GET` | `/health` | Sağlık kontrolü JSON (`{"status":"ok","jobs_count":...}`) |
| `GET` | `/api/status` | Çalışan iş kimlikleri, toplam koşum sayısı, son koşum zamanı |
| `GET` | `/api/agents` | Desteklenen headless agent profilleri ve yerel erişilebilirlik |
| `GET` | `/api/prompts` | Kayıtlı promptlar JSON dizisi |
| `POST` | `/api/repo-inspect` | Yerel dizinin Git durumunu, branch ve commit bilgisini incele (`git >= 2.31` gerekir) |
| `POST` | `/api/script-check` | Betik sözdizimini doğrula (`.sh` için `bash -n`, `.ps1` için PowerShell) |
| `POST` | `/api/jobs` | JSON'dan insan onaylı toplu iş oluşturma |
| `POST` | `/api/*/draft` | `AgentDrafter` ile salt-okunur yerel agent form taslağı |
| `GET`/`POST` | `/jobs/*` | İş oluşturma, düzenleme, etkinleştirme, silme ve arka planda çalıştırma |
| `GET`/`POST` | `/chains/*` | Zincir listesi, CRUD, çalıştırma ve handoff inceleme |
| `GET`/`POST` | `/prompts/*` | Prompt Kütüphanesi CRUD |
| `GET`/`POST` | `/scripts/*` | Betik Kütüphanesi CRUD |
| `GET`/`POST` | `/reports`, `/reports/delete`, `/reports/bulk_delete` | Rapor Arşivi, temizlenmiş HTML/ham indirme ve güvenli silme |
| `GET`/`POST` | `/system`, `/system/check-updates` | Ortam tanılaması (`klim doctor`) ve sürüm kontrolü |
| `GET`/`POST` | `/cron`, `/cron/install`, `/cron/remove` | Kullanıcı seviyesi zamanlayıcı yönetimi |
| `GET`/`POST` | `/logs`, `/logs/:key/clear` | `ui-spawn` / `cron` loglarını görüntüleme ve temizleme |

## Veri Şemaları

### Job (`<data_dir>/jobs.json`)

- `id` (string, zorunlu): `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`
- `name` (string, zorunlu): Görünen ad
- `enabled` (boolean, varsayılan `false`): `klim run --all` ve zamanlayıcıya dahil olma durumu
- `repo_dir` (string, zorunlu): Hedef yerel depo yolu
- `workspace_mode` (string, varsayılan `read_only`): `read_only`, `worktree_write` veya `worktree_autonomous`
- `base_ref` (string, opsiyonel): İzole dalın kesileceği revspec (öncelik: devam edilen zincir dalı &gt; önceki adımın worktree dalı &gt; `base_ref` &gt; `HEAD`)
- `agent_type` (string, varsayılan `agy`): `agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`
- `agent_bin`, `agent_model`, `agent_args` (string, opsiyonel)
- `source_type` (string, varsayılan `prompt`): `prompt`, `inline` veya `file`
- `script_path` (string, opsiyonel)
- `audit_prompt` (string): Agent'a gönderilen prompt metni
- `context_report_path` (string, opsiyonel): Prompt'a eklenen kayıtlı `.md` raporu (`KLIM_INLINE_REPORT_MAX_BYTES` ile sınırlanır)
- `timeout_sec` (integer, varsayılan `300`, aralık `1..86400`)
- `report_dir` (string, varsayılan `<data_dir>/reports`)
- `cron_expr` (string, varsayılan `0 2 * * *`)

### HistoryRecord (`<data_dir>/history.jsonl`)

Satır başına tek JSON nesnesi: `run_id`, `timestamp`, `job_id`, `job_name`, `repo_dir`, `workspace_mode`, `agent_type`, `source_type`, `duration_sec`, `exit_code`, `status` (`ok`, `error`, `timeout`, `skipped_locked`, `interrupted`), `dirty_tree`, `commit`, `report_file`; opsiyonel worktree ve zincir alanları.

### Chain (`<data_dir>/chains.json`)

- `id` (string, zorunlu), `name` (string, zorunlu), `description` (opsiyonel)
- `enabled` (boolean, varsayılan `true`)
- `steps` (string dizisi, zorunlu): Sıralı `job_id` listesi
- `cron_expr` (opsiyonel), `stop_on_error` (varsayılan `true`)
- `handoff_mode` (varsayılan `best_effort`): `best_effort` veya `strict`

### Yapılandırılmış handoff zarfı (`klim-handoff`)

```json
{
  "continue": true,
  "severity": "info|low|medium|high|critical",
  "summary": "Sonraki adım için özlü özet",
  "next_focus": ["Doğrulanacak belirli dosya veya bulgu"],
  "data": {}
}
```

`"continue": false` ayarı sonraki adımları temiz şekilde durdurur (`stop_reason: "stopped_by_handoff"`, kalan adımlar `skipped_by_handoff`).

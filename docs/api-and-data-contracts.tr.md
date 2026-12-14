# API ve Veri Kontratları

[English](api-and-data-contracts.md) | Türkçe

Bu belge, Klim'in CLI komutlarını, çıkış kodlarını, HTTP uç noktalarını ve dosya tabanlı JSON/JSONL şemalarını tanımlar.

## CLI Komutları

Global seçenek: `--lang <en|tr>` (veya `KLIM_LANG=en|tr`). Varsayılan dil kanonik İngilizcedir (`en`).

| Komut | Amaç | Önemli Seçenekler |
|---|---|---|
| `klim run [JOB_ID]` | Tek bir işi veya tüm aktif işleri çalıştır | `--all`, `--dry-run`, `--json` |
| `klim status` | Özet metrikleri ve aktif veri dizinini göster | `--json` |
| `klim doctor` | OS, Ruby, veri dizini, Git, zamanlayıcı ve agent durumunu kontrol et | `--json` |
| `klim jobs <action>` | İş yönetimi (`list`, `show`, `create`, `delete`, `enable`, `disable`) | `--id`, `--name`, `--repo`, `--agent`, `--prompt-id`, `--source`, `--json` |
| `klim prompts <action>` | Yeniden kullanılabilir prompt yönetimi (`list`, `show`, `create`, `delete`) | `--id`, `--title`, `--content`, `--file`, `--json` |
| `klim agents` | Desteklenen headless agent'ları ve yerel kurulum durumlarını listele | `--json` |
| `klim history` | Koşum geçmişini incele | `--job`, `--status`, `--limit`, `--json` |
| `klim reports [JOB_ID]` | Son rapor içeriğini yazdır veya rapor yollarını listele | `--path` |
| `klim schedule <action>` (alias: `cron`) | Kullanıcı seviyesi zamanlayıcı yönetimi (`preview`, `install`, `remove`, `status`) | Yok |
| `klim ui` | İsteğe bağlı yerel Web UI'yi başlat | `--host`, `--port` |
| `klim completion <shell>` | Kabuk tamamlama betiğini yazdır | `bash`, `zsh`, `fish`, `pwsh` |
| `klim version` | Sürümü yazdır | Yok |

### Çıkış Kodları

- `0`: Komut başarılı veya çalıştırılan tüm işler `ok` / `skipped_locked` durumunda bitti.
- `1`: Bir veya daha fazla iş `error` ya da `timeout` ile bitti veya zamanlayıcı komutu başarısız oldu.
- `2`: Bilinmeyen komut, geçersiz bayrak, desteklenmeyen kabuk veya `ValidationError`.

## HTTP Uç Noktaları (`klim ui`, varsayılan `http://127.0.0.1:4567`)

| Method | Path | Amaç |
|---|---|---|
| GET | `/` | Dashboard özeti, iş tablosu, canlı durum, filtrelenebilir koşumlar |
| GET | `/lang/:locale` | `klim_lang` çerezi ile arayüz dilini değiştir (`en` veya `tr`) |
| GET | `/health` | Sağlık kontrolü JSON (`{"status":"ok","jobs_count":...}`) |
| GET | `/api/status` | Çalışan iş kimlikleri, toplam koşum sayısı, son koşum zamanı |
| GET | `/api/agents` | Desteklenen headless agent profilleri ve yerel erişilebilirlik |
| GET | `/api/prompts` | Kayıtlı promptlar JSON dizisi |
| GET | `/api/repo-inspect?path=...` | Yerel dizinin Git durumunu, branch ve commit bilgisini incele |
| POST | `/api/script-check` | Bash sözdizimini doğrula (`bash -n`) |
| GET/POST | `/jobs`, `/jobs/new`, `/jobs/:id`, `/jobs/:id/toggle`, `/jobs/:id/delete`, `/jobs/:id/run`, `/jobs/run-all` | İş CRUD ve arka plan çalıştırma |
| GET/POST | `/prompts`, `/prompts/new`, `/prompts/:id`, `/prompts/:id/delete` | Prompt Kütüphanesi CRUD |
| GET/POST | `/scripts`, `/scripts/new`, `/scripts/:name`, `/scripts/:name/delete` | Betik Kütüphanesi CRUD |
| GET | `/reports?file=...&view=raw` | Temizlenmiş HTML veya ham Markdown / `.err.log` görüntüleyici |
| GET/POST | `/cron`, `/cron/install`, `/cron/remove` | Kullanıcı seviyesi zamanlayıcı yönetimi |
| GET/POST | `/logs`, `/logs/:key/clear` | `ui-spawn` / `cron` loglarını görüntüle ve temizle |

## Veri Şemaları

### Job (`<data_dir>/jobs.json`)

- `id` (string, zorunlu): `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`
- `name` (string, zorunlu): Görünen ad
- `enabled` (boolean, varsayılan `false`): `klim run --all` ve zamanlayıcıya dahil olma durumu
- `repo_dir` (string, zorunlu): Hedef yerel depo yolu
- `agent_type` (string, varsayılan `agy`): `agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`
- `agent_bin`, `agent_model`, `agent_args` (string, opsiyonel)
- `source_type` (string, varsayılan `prompt`): `prompt`, `inline` veya `file`
- `script_path` (string, opsiyonel): `file` için zorunlu, `inline` için otomatik yönetilir, `prompt` için `null`
- `audit_prompt` (string): Agent'a gönderilen prompt metni
- `timeout_sec` (integer, varsayılan `300`, aralık `1..86400`)
- `report_dir` (string, varsayılan `<data_dir>/reports`)
- `cron_expr` (string, varsayılan `0 2 * * *`)

### HistoryRecord (`<data_dir>/history.jsonl`)

Satır başına tek JSON nesnesi: `run_id`, `timestamp`, `job_id`, `job_name`, `repo_dir`, `agent_type`, `source_type`, `duration_sec`, `exit_code`, `status` (`ok`, `error`, `timeout`, `skipped_locked`), `dirty_tree`, `commit` (`hash`, `message`), `report_file`.

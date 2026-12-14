# API ve veri kontratları

[English](api-and-data-contracts.md) | Türkçe

Bu belge, Klim'in HTTP uç noktalarını, CLI komutlarını ve dosya tabanlı JSON/JSONL veri şemalarını tanımlar. Tüm alan ve davranışlar doğrudan kaynak koddan doğrulanmıştır.

## Kurallar (conventions)

- **Temel adres:** `http://127.0.0.1:4567` (değiştirmek için [Yapılandırma referansı](config-reference.md)).
- **Kimlik doğrulama:** Yok (yalnızca yerel loopback için tasarlanmıştır).
- **İstek biçimi:** Yönetim uç noktaları `application/x-www-form-urlencoded` form verisi kabul eder.
- **Yanıt biçimi:** `/health` JSON, `/reports?view=raw` ve `.err.log` dosyaları `text/plain; charset=utf-8`, diğer dashboard uç noktaları HTML veya yönlendirme (`302` / `303`) döner.
- **Boş değer vs. atlanan alan:** `POST /jobs` ve `POST /jobs/:id` uç noktalarında opsiyonel alanlar boş veya eksik bırakıldığında sunucu varsayılan değerleri uygular (`Job` tablosundaki Default sütunu). `enabled` alanı yalnızca `true`, `1`, `on` veya `yes` değerlerinde `true` kabul edilir; eksikse `false` olur.

## HTTP uç noktaları

| Method | Path | Amaç | İstek | Yanıt | Hatalar |
|---|---|---|---|---|---|
| GET | `/` | Dashboard özeti, iş listesi, canlı kilit durumu ve filtrelenebilir son koşumlar (en fazla 100 kayıt) | opsiyonel `job_id`, `status`, `notice`, `error` query parametreleri | `200` HTML | - |
| GET | `/health` | Sağlık kontrolü ve kayıtlı iş sayısı | yok | `200` JSON `{"status":"ok","jobs_count":<int>}` | - |
| GET | `/api/status` | Çalışan iş kimlikleri, toplam koşum sayısı ve son koşum zamanı (canlı dashboard yoklaması) | yok | `200` JSON `{"running_job_ids":[...],"total_runs":<int>,"last_run_at":<string\|null>}` | - |
| GET | `/jobs/new` | Yeni iş oluşturma formu | yok | `200` HTML | - |
| POST | `/jobs` | Yeni denetim işi oluştur | [JobForm](#jobform) | `302`/`303` redirect `/` | `422` |
| POST | `/jobs/run-all` | Tüm aktif (`enabled: true`) işleri arka planda başlat | opsiyonel `dry_run=1` | `302`/`303` redirect `/` | - |
| GET | `/jobs/:id/edit` | Mevcut işi düzenleme formu (inline betik geri yüklenir) | path `id` | `200` HTML | `404` |
| POST | `/jobs/:id` | Mevcut işi güncelle | path `id`, [JobForm](#jobform) | `302`/`303` redirect `/` | `404`, `422` |
| POST | `/jobs/:id/toggle` | İşin `enabled` durumunu tersine çevir | path `id` | `302`/`303` redirect `/` | `404` |
| POST | `/jobs/:id/delete` | İşi ve varsa inline betiğini sil | path `id` | `302`/`303` redirect `/` | `404` |
| POST | `/jobs/:id/run` | İşi arka planda başlat (`Process.spawn`) | path `id`, opsiyonel `dry_run=1` | `302`/`303` redirect `/` | `404` |
| GET | `/reports` | Raporu güvenli HTML veya ham metin olarak göster | query `file` (zorunlu), `view=raw` (opsiyonel) | `200` HTML veya `text/plain` | `403` |
| GET | `/cron` | Kullanıcı crontab önizlemesi ve mevcut `crontab -l` içeriğini göster | opsiyonel `notice`, `error` | `200` HTML | - |
| POST | `/cron/install` | Önerilen Klim zamanlama bloğunu mevcut kullanıcının zamanlayıcısına ekle/güncelle | yok | `302`/`303` redirect `/cron` | - |
| POST | `/cron/remove` | Yalnızca Klim görevlerini kullanıcının zamanlayıcısından kaldır | yok | `302`/`303` redirect `/cron` | - |
| GET | `/logs` | `ui-spawn.log` ve `cron.log` son 200 satırını göster | opsiyonel `notice`, `error` | `200` HTML | - |
| POST | `/logs/:key/clear` | İzin verilen log dosyasını (`ui-spawn` veya `cron`) temizle | path `key` | `302`/`303` redirect `/logs` | `404` |
| GET | `/prompts` | `data/prompts.json` içindeki kayıtlı görev promptlarını listele | opsiyonel `notice`, `error` | `200` HTML | - |
| GET | `/prompts/new` | Yeni prompt oluşturma formu | yok | `200` HTML | - |
| POST | `/prompts` | Yeni promptu `data/prompts.json` içine atomik olarak kaydet | form `id`, `title`, `description`, `content` | `302`/`303` redirect `/prompts` | `422` |
| GET | `/prompts/:id/edit` | Mevcut promptu düzenleme formu | path `id` | `200` HTML | `404` |
| POST | `/prompts/:id` | Mevcut promptu güncelle | path `id`, form `title`, `description`, `content` | `302`/`303` redirect `/prompts` | `404`, `422` |
| POST | `/prompts/:id/delete` | Promptu `data/prompts.json` içinden sil | path `id` | `302`/`303` redirect `/prompts` | `404` |
| GET | `/api/prompts` | Tüm kayıtlı promptları JSON dizisi olarak döner | yok | `200` JSON | - |
| GET | `/scripts` | `data/scripts/` altındaki tüm betikleri ve onları kullanan işleri listele | opsiyonel `notice`, `error` | `200` HTML | - |
| GET | `/scripts/new` | Yeni Bash betiği oluşturma formu (hazır şablonlarla) | yok | `200` HTML | - |
| POST | `/scripts` | Yeni betiği `bash -n` kontrolüyle `data/scripts/<name>.sh` olarak kaydet (`0755`) | form `name`, `content` | `302`/`303` redirect `/scripts` | `422` |
| GET | `/scripts/:name/edit` | Mevcut betiği düzenleme formu | path `name` | `200` HTML | `404` |
| POST | `/scripts/:name` | Mevcut betiği `bash -n` kontrolüyle güncelle | path `name`, form `content` | `302`/`303` redirect `/scripts` | `404`, `422` |
| POST | `/scripts/:name/delete` | Betik dosyasını `data/scripts/` altından sil | path `name` | `302`/`303` redirect `/scripts` | `404` |
| GET | `/api/agents` | Desteklenen headless agent profillerini (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) ve kurulum durumlarını döner | yok | `200` JSON | - |
| GET | `/api/repo-inspect` | Verilen dizinin mevcutluğunu, Git deposu durumunu, branch ve commit bilgisini döner | query `path` | `200` JSON | - |
| POST | `/api/script-check` | Gönderilen Bash içeriğini `/bin/bash -n` ile sözdizimi açısından doğrular | form `content` | `200` JSON `{"ok":<bool>,"error":<string\|null>}` | - |

### Uç nokta semantiği

- **POST `/jobs`:** Başarılı kayıtta `source_type` değeri `inline` ise `inline_script` metni `data/scripts/<id>.sh` dosyasına `\n` satır sonuyla yazılır ve `chmod 0755` uygulanır. Doğrulama hatasında `422` döner ve form yeniden çizilir.
- **POST `/jobs/run-all`:** Aktif iş yoksa `/?error=...` ile yönlendirir; varsa `bin/runner.rb` sürecini argümansız olarak `Process.spawn` + `Process.detach` ile başlatır.
- **POST `/jobs/:id`:** URL içindeki `:id` otoritedir; form gövdesindeki `id` alanı yok sayılır ve mevcut işin kimliği korunur.
- **POST `/jobs/:id/toggle`:** `data/jobs.json` içindeki `enabled` değerini atomik olarak tersine çevirir.
- **POST `/jobs/:id/delete`:** `data/jobs.json` kaydını kaldırır ve `data/scripts/<id>.sh` dosyası varsa siler. Geçmiş koşum kayıtları (`data/history.jsonl`) ve üretilmiş raporlar silinmez.
- **POST `/jobs/:id/run`:** `bin/runner.rb <id>` sürecini `Process.spawn` + `Process.detach` ile başlatır (`dry_run=1` ise `AUDIT_DRY_RUN=1` eklenir); çıktı `data/logs/ui-spawn.log` dosyasına eklenir. Aynı iş zaten çalışıyorsa runner `skipped_locked` kaydı oluşturur.
- **GET `/reports`:** `file` göreli verilirse `data/reports/` altında çözülür; mutlak yol da kabul edilir ancak `File.realpath` sonucunun yapılandırılmış rapor dizinlerinden birinin altında olması ve `.md` veya `.err.log` ile bitmesi zorunludur. `.err.log` dosyaları `view` parametresinden bağımsız olarak `text/plain` döner.
- **POST `/cron/install` ve `/cron/remove`:** `bin/setup_cron.sh` betiğini argüman dizisiyle (`--install --yes` veya `--remove`) çalıştırır; sistem crontab'ına dokunmaz.
- **POST `/logs/:key/clear`:** Yalnızca beyaz listedeki `ui-spawn` ve `cron` anahtarlarını kabul eder; diğer tüm anahtarlarda `404` döner.

## CLI komutları

| Komut | Amaç | Argümanlar | Çıktı |
|---|---|---|---|
| `bundle exec bin/klim <cmd>` | Tam headless CLI (`run`, `status`, `jobs`, `prompts`, `agents`, `history`, `reports`, `cron`, `ui`, `completion`, `version`) | alt komut + `--json`, `--dry-run` vb. | Tablo veya `--json` ile makine okunur JSON |
| `bundle exec bin/klim completion <shell>` | Kabuk tamamlama betiği üretir (`__complete` ile dinamik iş/prompt/agent tamamlaması) | `bash`, `zsh`, `fish`, `pwsh` | İlgili kabuk için completion betiği |
| `bundle exec ruby bin/runner.rb` | Tüm aktif (`enabled: true`) işleri sırayla çalıştırır | yok | Her iş için stdout'a 1 satır [HistoryRecord](#historyrecord) JSON |
| `bundle exec ruby bin/runner.rb <job_id>` | Yalnızca belirtilen işi çalıştırır | `<job_id>` | Stdout'a 1 satır [HistoryRecord](#historyrecord) JSON |
| `bundle exec ruby bin/ui.rb` | Yerel dashboard sunucusunu başlatır | yok | Puma HTTP sunucusu (`127.0.0.1:4567`) |
| `./bin/setup_cron.sh [secenek]` | Mevcut kullanıcının crontab bloğunu önizler, ekler veya kaldırır | `--preview`, `--install [--yes|-y]`, `--remove`, `--help|-h` | Crontab bloğu önizlemesi veya durum mesajı |

### Shell completion kurulumu

- **Bash:** `eval "$(bundle exec bin/klim completion bash)"`
- **Zsh:** `eval "$(bundle exec bin/klim completion zsh)"`
- **Fish:** `bundle exec bin/klim completion fish | source`
- **PowerShell (`pwsh`):** `bundle exec bin/klim completion pwsh | Out-String | Invoke-Expression`

### CLI çıkış kodları

`bin/klim` ve `bin/runner.rb`:
- `0`: Komut veya çalıştırılan tüm işler `ok` / `skipped_locked` durumunda tamamlandı.
- `1`: En az bir iş `error` veya `timeout` ile sonuçlandı (veya `cron` alt komutu başarısız oldu).
- `2`: Geçersiz komut, bilinmeyen bayrak, desteklenmeyen shell veya doğrulama hatası (`ValidationError`).

`bin/setup_cron.sh`:
- `0`: Önizleme, kurulum, kaldırma veya kullanıcı iptali tamamlandı.
- `1`: `ruby`, `bundle` veya `crontab` komutu bulunamadı.
- `2`: Bilinmeyen komut satırı parametresi.

## Veri şemaları (DTO kataloğu)

### Job

Source: `lib/audit_manager/job_store.rb`, `data/jobs.json`

| Alan | Wire tipi | Zorunlu | Varsayılan | Kısıtlar | Anlamı |
|---|---|---|---|---|---|
| `id` | string | yes | - | `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`, benzersiz | İşin benzersiz kimliği; betik ve kilit dosya adında kullanılır. |
| `name` | string | yes | - | boş olamaz | Dashboard ve raporlarda görünen iş adı. |
| `enabled` | boolean | no | `false` | `true` / `false` | Toplu `bin/runner.rb` ve `setup_cron.sh` çalışmasına dahil olup olmadığı. |
| `repo_dir` | string | yes | - | boş olamaz; `File.expand_path` uygulanır | Denetlenecek yerel depo dizini. |
| `agy_bin` | string | no | `AUDIT_DEFAULT_AGY_BIN` veya `"agy"` | - | `agy` CLI çalıştırılabilir adı veya tam yolu. |
| `audit_prompt` | string | no | varsayılan salt-okunur prompt (`Config#default_audit_prompt`) | - | Betiğe `AUDIT_PROMPT` olarak aktarılan denetim talimatı. |
| `source_type` | string ([SourceType](#sourcetype)) | yes | - | `"inline"` veya `"file"` | Betik kaynağının saklanma biçimi. |
| `script_path` | string | if `source_type == "file"` | `inline` için `data/scripts/<id>.sh` | `File.expand_path` uygulanır | Çalıştırılacak betiğin tam yolu. |
| `timeout_sec` | integer | yes | - | `1..86400` | Betiğin maksimum çalışma süresi (saniye). |
| `report_dir` | string | no | `data/reports` | `File.expand_path` uygulanır | Rapor ve `.err.log` çıktılarının yazılacağı dizin. |
| `cron_expr` | string | no | `"0 2 * * *"` | bilgi/zamanlama ifadesi | `setup_cron.sh` tarafından kullanılan cron zamanlaması. |

Örnek (`data/jobs.json` öğesi, açıklayıcı):

```json
{
  "id": "sample-local-audit",
  "name": "Ornek Yerel Depo Denetimi",
  "enabled": true,
  "repo_dir": "/path/to/kilim",
  "agy_bin": "agy",
  "audit_prompt": "Bu yerel depoda YALNIZCA salt-okunur (read-only) bir denetim yap.",
  "source_type": "inline",
  "script_path": "/path/to/kilim/data/scripts/sample-local-audit.sh",
  "timeout_sec": 300,
  "report_dir": "/path/to/kilim/data/reports",
  "cron_expr": "0 2 * * *"
}
```

### JobForm

Source: `bin/ui.rb`, `views/job_form.erb`

[Job](#job) alanlarına ek olarak aşağıdaki form alanını kabul eder:

| Alan | Wire tipi | Zorunlu | Varsayılan | Kısıtlar | Anlamı |
|---|---|---|---|---|---|
| `inline_script` | string | if `source_type == "inline"` | - | boş olamaz | `data/scripts/<id>.sh` olarak kaydedilen Bash betiği. |

### HistoryRecord

Source: `lib/audit_manager/runner.rb`, `data/history.jsonl`

| Alan | Wire tipi | Zorunlu | Varsayılan | Kısıtlar | Anlamı |
|---|---|---|---|---|---|
| `run_id` | string (UUID) | yes | - | UUID v4 | Koşumun benzersiz kimliği. |
| `timestamp` | string (ISO 8601) | yes | - | - | Koşumun kaydedildiği zaman damgası. |
| `job_id` | string | yes | - | - | İlgili işin kimliği. |
| `job_name` | string | yes | - | - | Koşum anındaki iş adı. |
| `repo_dir` | string | yes | - | - | Koşum anındaki depo dizini. |
| `source_type` | string ([SourceType](#sourcetype)) | yes | - | `"inline"` veya `"file"` | Koşum anındaki betik kaynak tipi. |
| `duration_sec` | number (float) | yes | - | `>= 0.0` | Çalışma süresi (saniye, 2 ondalık). `skipped_locked` için `0.0`. |
| `exit_code` | integer or null | yes | `null` | `timeout` ve `skipped_locked` için `null` | Betik çıkış kodu. |
| `status` | string ([RunStatus](#runstatus)) | yes | - | bkz. enum | Koşum sonuç durumu. |
| `dirty_tree` | boolean | yes | `false` | - | `git status --porcelain` çıktısı boş değilse `true`. |
| `commit` | object ([CommitInfo](#commitinfo)) | yes | - | - | Koşum anındaki son commit bilgisi. |
| `report_file` | string or null | yes | `null` | `skipped_locked` için `null` | Oluşturulan `.md` raporunun tam yolu. |

Örnek (`data/history.jsonl` satırı, açıklayıcı):

```json
{
  "run_id": "1fe1a356-0c4a-41e4-bb82-37353393014e",
  "timestamp": "2026-12-14T09:46:28+03:00",
  "job_id": "demo-inline",
  "job_name": "Demo Inline Audit",
  "repo_dir": "/path/to/kilim",
  "source_type": "inline",
  "duration_sec": 0.02,
  "exit_code": 0,
  "status": "ok",
  "dirty_tree": true,
  "commit": { "hash": "b74b616", "message": "init: home repo with gitignore, AGENTS.md, and agent configs" },
  "report_file": "/path/to/kilim/data/reports/audit-demo-inline-20261214-094628.md"
}
```

### CommitInfo

Source: `lib/audit_manager/git_inspector.rb`

| Alan | Wire tipi | Zorunlu | Varsayılan | Anlamı |
|---|---|---|---|---|
| `hash` | string or null | yes | `null` | `git rev-parse --short HEAD` çıktısı. Git deposu değilse `null`. |
| `message` | string or null | yes | `null` | `git log -1 --pretty=%s` çıktısı. Git deposu değilse `null`. |

## Enum tabloları

### SourceType

| Değer | Anlamı |
|---|---|
| `inline` | Betik web formundan girilir ve `data/scripts/<job_id>.sh` olarak saklanır. |
| `file` | Mevcut bir betik dosyasının mutlak yolu (`script_path`) kullanılır. |

### RunStatus

| Değer | Anlamı |
|---|---|
| `ok` | Betik `0` çıkış koduyla tamamlandı. |
| `error` | Betik `0` dışı çıkış koduyla bitti veya `repo_dir`/`script_path` bulunamadı (`exit_code: 127`). |
| `timeout` | Betik `timeout_sec` süresini aştı ve süreç grubu sonlandırıldı. |
| `skipped_locked` | İşin lock dosyası başka bir süreç tarafından tutulduğu için koşum atlandı. |

## HTTP hataları

| Status | Ne zaman | Gövde |
|---|---|---|
| `403` | `/reports` isteğinde `file` boş, mevcut değil, izin verilen rapor dizinleri dışında veya uzantısı `.md`/`.err.log` değil | Düz metin: `Erisim reddedildi veya rapor bulunamadi.` |
| `404` | İş kimliği `data/jobs.json` içinde bulunamadı | Düz metin: `Is bulunamadi.` |
| `422` | Form doğrulama hatası (`ValidationError`) | Hata mesajlı HTML iş formu |

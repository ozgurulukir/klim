# API ve Veri Kontratları

[English](api-and-data-contracts.md) | Türkçe

Bu belge, Klim'in CLI komutlarını, çıkış kodlarını, HTTP uç noktalarını ve dosya tabanlı JSON/JSONL şemalarını tanımlar.

## CLI Komutları

Global seçenek: `--lang <en|tr>` (veya `KLIM_LANG=en|tr`). Varsayılan dil kanonik İngilizcedir (`en`).

| Komut | Amaç | Önemli Seçenekler |
|---|---|---|
| `klim run [JOB_ID]` | Tek bir işi veya tüm aktif işleri çalıştır | `--all`, `--dry-run`, `--fetch`, `--require-clean`, `--json` |
| `klim status` | Özet metrikleri, aktif koşumları ve aktif veri dizinini göster | `--json` |
| `klim locks` | Aktif ve bayat iş/zincir kilit dosyalarını incele, yalnızca tutulmayanları temizle | `--json`, `--prune` |
| `klim doctor` | OS, Ruby, veri dizini, Git, zamanlayıcı ve agent durumunu kontrol et | `--json`, `--no-update-check` |
| `klim jobs <action>` | İş yönetimi (`list`, `show`, `create`, `update`, `delete`, `enable`, `disable`) | `--id`, `--name`, `--repo`, `--agent`, `--prompt-id`, `--source`, `--workspace`, `--base-ref`, `--confirm-workspace-mode`, `--dry-run`, `--json` (tüm eylemler) |
| `klim chains <action>` | Lineer iş zincirlerini yönetme ve çalıştırma (`list`, `show`, `create`, `update`, `delete`, `enable`, `disable`, `run`, `runs`, `validate`) | `--id`, `--name`, `--steps`, `--cron`, `--handoff`, `--max-duration`, `--preamble-file`, `--suffix-file`, `--stop-on-error`, `--continue-on-error`, `--strict`, `--dry-run`, `--exclusive`, `--fetch`, `--require-clean`, `--cleanup[=success\|always]`, `--check-refs`, `--file`, `--json` (tüm eylemler) |
| `klim prompts <action>` | Yeniden kullanılabilir prompt yönetimi (`list`, `show`, `create`, `update`, `delete`) | `--id`, `--title`, `--content`, `--file`, `--dry-run`, `--json` (tüm eylemler) |
| `klim agents` | Desteklenen headless agent'ları ve yerel kurulum durumlarını listele | `--json` |
| `klim history` | Koşum geçmişini incele | `--job`, `--status`, `--limit`, `--json` |
| `klim reports [JOB_ID]` | Son rapor içeriğini yazdır veya rapor yollarını listele | `--path` |
| `klim schedule <action>` (alias: `cron`) | Kullanıcı seviyesi zamanlayıcı yönetimi (`preview`, `install`, `remove`, `status`) | Yok |
| `klim gc` | Aktif kilitli koşumlara dokunmadan bayat geçici worktree'leri temizle | `--dry-run`, `--json` |
| `klim ui` | İsteğe bağlı yerel Web UI'yi başlat | `--host`, `--port` |
| `klim completion <shell>` | Kabuk tamamlama betiğini yazdır | `bash`, `zsh`, `fish`, `pwsh` |
| `klim version` | Sürümü yazdır veya RubyGems'de yeni sürüm olup olmadığını kontrol et | `--check`, `--json` |

### JSON Çıktı Kontratları

- `klim run --json` NDJSON üretir: çalıştırılan her iş için tek satırda tek kompakt JSON nesnesi; çalıştırılacak iş yoksa stdout boş kalır. `--all` tüm aktif işleri sırayla çalıştırır ve her iş için bir satır yazar.
- Diğer tüm `--json` komutları tek bir biçimlendirilmiş JSON değeri üretir: tek kayıt komutlarında nesne (`status`, `doctor`, `version`, `jobs show|create|update|delete|enable|disable`, `chains show|create|update|delete|enable|disable|run`, `prompts show|create|update|delete`, `gc`), liste komutlarında dizi (boşsa `[]`) (`jobs list`, `chains list`, `chains runs`, `prompts list`, `agents`, `history`).
- `--json`, `jobs`, `chains` ve `prompts` komutlarının `delete`, `enable` ve `disable` dahil tüm eylemleri ve `klim locks` tarafından kabul edilir.
- `klim status --json` ve `GET /api/status`, şu anda tutulan (veya okunamayan/bilinmeyen) koşum kilitleri için `{ "kind": "job"|"chain", "id": ..., "lock_file": ... }` girdileri içeren `active_runs` alanını ekler; bilinmeyen probeler `"status": "unknown"` ekler ve asla boşta olarak raporlanmaz. Dahili depo kilitleri hariç tutulur. Bu alan eklemeli ve geriye dönük uyumludur.
- `klim locks --json`, aynı girdi şekliyle `{ "active": [...], "stale": [...] }` üretir; her girdide `"active": true|false|null` (`null` bilinmeyen probeler için) bulunur ve `lock_file` göre sıralanır. `--prune` ek olarak `"pruned": <sayı>` bildirir ve yalnızca tutulmayan (`:idle`) iş/zincir kilit dosyalarını `LOCK_EX | LOCK_NB` alarak kaldırır.

### Çıkış Kodları

- `0`: Komut başarılı veya çalıştırılan tüm işler `ok` / `skipped_locked` durumunda bitti.
- `1`: Bir veya daha fazla iş `error` ya da `timeout` ile bitti, bir zincir koşumu `error` veya `timeout` ile sonuçlandı, zamanlayıcı komutu başarısız oldu, `klim doctor` veri dizininin yazılabilir olmadığını saptadı, `klim gc` bayat bir worktree'yi veya yetim bir hooks dizinini kaldıramadı, `klim chains validate` bir veya daha fazla hata bulgusu saptadı (yalnızca uyarılar `0` ile çıkar) ya da `klim chains runs <CHAIN_ID>` mevcut bir zincirde kayıtlı koşum bulamadı (`--json` ile `[]` üretir).
- `2`: Bilinmeyen komut, geçersiz bayrak, desteklenmeyen kabuk veya `ValidationError` (`klim chains create/update --strict` lint hatalarında kaydetmeyi reddeder; `klim chains run --exclusive` global zincir kilidinde çakışırsa hata verir).

### CLI Argüman Doğrulaması

- `--version` / `-v` yalnızca global seçenektir; alt komutlar bunu `2` çıkış koduyla reddeder (`klim version` veya `klim --version` kullanın).
- Sayısal seçenekler (`--timeout`, `--limit`, `--port`) yalnızca onluk basamak kabul eder (taban 10): `0x10` reddedilir, `010` ise `8` değil `10` anlamına gelir.
- `klim jobs create` ve `klim jobs update` içinde `--prompt-id` ve `--prompt` birlikte kullanılamaz; bilinmeyen seçenekler ve fazla konumsal argümanlar `2` çıkış koduyla reddedilir.
- `klim jobs|chains|prompts update <id>` kaydedilmiş bir kaydı yerinde düzenler: verilmeyen bayraklar saklanan alanı değiştirmez ve hiçbir değişiklik bayrağı vermemek kullanım hatasıdır (çıkış `2`). `--dry-run` birleştirilmiş kaydı yazmadan basar; `--json` kaydedilmiş kaydı basar. Çalışma alanı modu yükseltmesi `--confirm-workspace-mode` gerektirir, `--args` agent-arg yasak listesine karşı doğrulanır ve çalışmakta olan bir işi güncellemek yazma olmadan temiz bir şekilde `2` çıkış koduyla başarısız olur. `--inline-file`, `--source inline` anlamına gelir ve `--script`, `--source file` anlamına gelir (`inline` modundan çıkmak saklanan betiği kaldırır, web formundaki gibi); web formunun aksine CLI, operatörün kendi makinesinde çalıştığı için `report_dir` ayarlayabilir. Zincir güncellemeleri `chains/<id>/runs/` altındaki geçmiş koşum manifestlerine asla dokunmaz.
- `klim chains validate <CHAIN_ID|--file PATH> [--check-refs] [--json]` salt okunurdur: temizlenmiş `{ "severity", "code", "message", "hint", "job_id"?, "step_index"? }` bulgularını `errors` ve `warnings` olarak ayırıp `ok` (hata yoksa `true`) ile raporlar; `--file` kaydetmeden önce aday zincir JSON nesnesini denetler, `--check-refs` adımların `base_ref` değerlerini inert Git ile çözer. `klim chains create/update --strict` aynı denetimi kaydetmeden önce ( `--dry-run` dahil) çalıştırır, hata bulgularında kaydı reddeder ve uyarıları stderr'e basar. `klim chains run --exclusive`, tüm zincir kimlikleri arasında koşumları seri hale getirmek için per-chain kilidinden önce `<data_dir>/locks/chains.lock` kilidini alır.

## HTTP Uç Noktaları (`klim ui`, varsayılan `http://127.0.0.1:4567`)

| Method | Path | Amaç |
|---|---|---|
| GET | `/` | Dashboard özeti, iş tablosu, canlı durum, filtrelenebilir koşumlar |
| GET | `/lang/:locale` | `klim_lang` çerezi ile arayüz dilini değiştir (`en` veya `tr`) |
| GET | `/health` | Sağlık kontrolü JSON (`{"status":"ok","jobs_count":...}`) |
| GET | `/api/status` | Çalışan iş kimlikleri, aktif koşumlar, toplam koşum sayısı, son koşum zamanı |
| GET | `/api/agents` | Desteklenen headless agent profilleri ve yerel erişilebilirlik |
| GET | `/api/prompts` | Kayıtlı promptlar JSON dizisi |
| POST | `/api/repo-inspect` | Yerel dizinin Git durumunu, branch ve commit bilgisini incele (`path` form parametresi; aynı köken gerekir) |
| POST | `/api/script-check` | Betik sözdizimini doğrula (`.sh` için `bash -n`, `.ps1` için PowerShell ayrıştırıcısı) |
| POST | `/api/jobs` | JSON'dan bir veya daha fazla iş sağla (insan onaylı toplu oluşturma) |
| POST | `/api/jobs/draft`, `/api/chains/draft`, `/api/prompts/draft`, `/api/scripts/draft` | `AgentDrafter` ile salt-okunur yerel agent form otomatik doldurma taslakları |
| GET | `/jobs/new`, `/jobs/:id/edit` | İş oluşturma ve düzenleme formları |
| POST | `/jobs`, `/jobs/:id` | İş oluşturma veya güncelleme |
| POST | `/jobs/:id/toggle`, `/jobs/:id/delete`, `/jobs/:id/run`, `/jobs/run-all` | Etkinleştirme/duraklatma, silme, arka planda çalıştırma veya tüm aktif işleri çalıştırma |
| GET | `/chains`, `/chains/new`, `/chains/:id/edit`, `/chains/:id/runs` | Zincir listesi, oluşturma/düzenleme formları ve koşum/handoff inceleme |
| POST | `/chains`, `/chains/:id`, `/chains/:id/toggle`, `/chains/:id/delete`, `/chains/:id/run` | Zincir oluşturma/güncelleme, etkinleştirme/duraklatma, silme ve arka planda çalıştırma |
| GET | `/prompts`, `/prompts/new`, `/prompts/:id/edit` | Prompt Kütüphanesi listesi ve oluşturma/düzenleme formları |
| POST | `/prompts`, `/prompts/:id`, `/prompts/:id/delete` | Prompt oluşturma, güncelleme ve silme |
| GET | `/scripts`, `/scripts/new`, `/scripts/:name/edit` | Betik Kütüphanesi listesi ve oluşturma/düzenleme formları |
| POST | `/scripts`, `/scripts/:name`, `/scripts/:name/delete` | Betik oluşturma, güncelleme ve silme |
| GET | `/reports`, `/reports?file=...&view=raw&download=1` | Rapor Arşivi ve temizlenmiş HTML/ham indirme görüntüleyici |
| POST | `/reports/delete` | Güvenli rapor silme |
| POST | `/reports/bulk_delete` | `report_files[]` için güvenli toplu silme (tüm yollar silmeden önce doğrulanır) |
| GET | `/system` | Ortam tanılaması (`klim doctor`) ve headless agent erişilebilirliği |
| POST | `/system/check-updates` | RubyGems güncelleme kontrolünü zorla ve durum bildirimiyle yönlendir |
| GET | `/cron` | Kullanıcı seviyesi zamanlayıcı önizleme ve durumu |
| POST | `/cron/install`, `/cron/remove` | Kullanıcı seviyesi zamanlayıcı kayıtlarını ekleme veya kaldırma |
| GET | `/logs` | `ui-spawn` / `cron` loglarını görüntüle |
| POST | `/logs/:key/clear` | Bir çalışma zamanı logunu temizle |

`/api/repo-inspect` incelemesi git >= 2.31 gerektirir; güvenlik için submodule
durumu ve transform-filter (örn. Git LFS) normalizasyonu yok sayılır, bu nedenle bu tür repolar kirli görünebilir.
Yol izin verilen bir kökün içinde kalmalıdır: Klim kurulum kökü, yapılandırılmış
bir job'un `repo_dir` alanı veya job formunun hızlı seçim açılır listesinde
sunacağı yerel bir depo (`GitInspector.discover_local_repos`, ör. `~/Projects`
altında doğrudan bir Git deposu). Kapsama, istenen yol ve her izin verilen kök
için `File.realpath` çözümlemesinden sonra kontrol edilir; tüm izin verilen
köklerin dışındaki mevcut yollar `403` ile reddedilir, `.git` dizini içermek
tek başına yetki değildir.

## Veri Şemaları

### Job (`<data_dir>/jobs.json`)

- `id` (string, zorunlu): `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`
- `name` (string, zorunlu): Görünen ad
- `enabled` (boolean, varsayılan `false`): `klim run --all` ve zamanlayıcıya dahil olma durumu
- `repo_dir` (string, zorunlu): Hedef yerel depo yolu
- `workspace_mode` (string, varsayılan `read_only`): `read_only`, `worktree_write` (izole `klim/<job_id>/<ts>` Git worktree dalında çalışır, değişiklikleri yerelde commit eder, asla push yapmaz ve worktree klasörünü temizler) veya `worktree_autonomous` (prompt'u agent'a izole `klim/...` dalını push etmesini ve `gh`/`glab` ile PR açma/güncelleme/birleştirme yapmasını söyler, ancak force-push yapmaması ve doğrudan `main`/`master`'a push etmemesi talimatını verir; bunlar Git düzeyinde zorunlu kılınan kurallar değil, prompt talimatlarıdır; aynı depodaki ardışık `worktree_autonomous` adımları mevcut `klim/...` dalını yeniden kullanır)
- `base_ref` (string, opsiyonel, varsayılan `""`): Yalnızca worktree modlarında — zincirde önceki adım dal sağlamadığında izole `klim/<job_id>/<ts>` dalının kesileceği revspec (dal, `origin/main` gibi remote-tracking ref, tag veya commit). Boş, deponun varsayılan dalı anlamına gelir (`refs/remotes/origin/HEAD`'den `origin/<branch>`, yoksa yerel varsayılan dal); varsayılan dal bilinmiyorsa `HEAD`'e düşer. Çalışma anı önceliği: devam edilen zincir dalı > önceki adımın worktree dalı > `base_ref` > varsayılan dal > `HEAD`. Klim kendi kendine asla fetch yapmaz; remote-tracking ref yalnızca son `git fetch` kadar tazedir ve çözülemezse koşum ipucuyla başarısız olur. Önce etkisiz `git fetch --prune origin` çalıştırmak için `KLIM_FETCH_BEFORE_RUN=1` veya `--fetch` kullanılabilir. Etkili ref ve kaynağı koşum geçmişine (`worktree_base_ref`, `worktree_base_source`: `continue`, `prev`, `job`, `default_branch` veya `head`), raporun Worktree Özetine (`Default Branch` dahil) ve script job'ları için `AUDIT_BASE_REF` ortam değişkenine kaydedilir
- `agent_type` (string, varsayılan `agy`): `agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`
- `agent_bin`, `agent_model`, `agent_args` (string, opsiyonel)
- `source_type` (string, varsayılan `prompt`): `prompt`, `inline` veya `file`
- `script_path` (string, opsiyonel): `file` için zorunlu, `inline` için otomatik yönetilir, `prompt` için `null`
- `audit_prompt` (string): Agent'a gönderilen prompt metni
- `context_report_path` (string, opsiyonel): Çalışma anında prompt'a eklenen kayıtlı `.md` raporu (rapor yolu korumasıyla çözümlenir; `KLIM_INLINE_REPORT_MAX_BYTES` ile sınırlanır)
- `timeout_sec` (integer, varsayılan `300`, aralık `1..86400`)
- `report_dir` (string, varsayılan `<data_dir>/reports`)
- `cron_expr` (string, varsayılan `0 2 * * *`)

### HistoryRecord (`<data_dir>/history.jsonl`)

Satır başına tek JSON nesnesi: `run_id`, `timestamp`, `job_id`, `job_name`, `repo_dir`, `workspace_mode` (her zaman yazılır, varsayılan `read_only`), `agent_type`, `source_type`, `duration_sec`, `exit_code`, `status` (`ok`, `error`, `timeout`, `skipped_locked`, `interrupted`), `default_branch` (`refs/remotes/origin/HEAD` veya yerel `HEAD`'den; bilinmiyorsa `null`), `base_commit` (worktree taban commit'i veya incelenen `HEAD` hash'i), `dirty_tree` (hedef depo çalışma ağacı durumu), `commit` (`hash`, `message`), `report_file`; worktree dalı korunduğunda `worktree_branch`, `changed_files_count`, `worktree_base_ref` ve `worktree_base_source`; zincir içinde çalıştırıldığında `chain_id`, `chain_run_id`, `step_index`. Zincir koşum manifestleri ve `klim chains runs <id> --json` adım kayıtları da her adımın koşum kaydından gelen `default_branch`, `base_commit` ve `dirty_tree` alanlarını taşır.

### Chain (`<data_dir>/chains.json`)

- `id` (string, zorunlu): `\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`
- `name` (string, zorunlu): Görünen ad
- `description` (string, opsiyonel)
- `enabled` (boolean, varsayılan `true`): `cron_expr` boş olmadığında OS zamanlayıcısına dahil olma durumu
- `steps` (string dizisi, zorunlu): Mevcut `job_id`'lerin sıralı listesi
- `cron_expr` (string, opsiyonel): Zincirin zamanlanmış çalıştırılması için 5 alanlı cron ifadesi
- `stop_on_error` (boolean, varsayılan `true`): `error`/`timeout`/`skipped_locked` durumunda kalan adımları durdur
- `handoff_mode` (string, varsayılan `best_effort`): `best_effort` (rapor alıntısına geri dönüş) veya `strict` (geçerli `klim-handoff` JSON'u yoksa adımı `invalid_output` ile başarısız sayma)
- `handoff_keys` (string dizisi, varsayılan `[]`): Her handoff zarfında zorunlu üst düzey anahtarlar; yalnızca `strict` modunda uygulanır
- `handoff_data_keys` (string dizisi, varsayılan `[]`): Handoff `data` nesnesinde zorunlu anahtarlar; yalnızca `strict` modunda uygulanır
- `prompt_preamble` (string, varsayılan `""`, en fazla 16.384 bayt): Her adımın prompt'undan önce eklenen zincir düzeyi metin (betik işlerinde `KLIM_CHAIN_PROMPT_PREAMBLE`)
- `prompt_suffix` (string, varsayılan `""`, en fazla 16.384 bayt): Önceki adım bağlamından sonra, `klim-handoff` çıktı sözleşmesinden önce eklenen zincir düzeyi metin (betik işlerinde `KLIM_CHAIN_PROMPT_SUFFIX`)
- `max_duration_sec` (tamsayı, varsayılan `0` = sınırsız, aralık `0..604800`): Tüm zincir koşumu için duvar saati bütçesi; kalan bütçeye sığmayan adım zinciri `stop_reason: "budget_exhausted"` ile durdurur ve kalan adımları `skipped` olarak işaretler (`status` `error`'a çevrilmez)

### Depo profili (`<data_dir>/repos.json`)

Kanonik depo yolu (`WorktreeManager.canonical_path`) ile anahtarlanan bir JSON nesnesi; `<data_dir>/locks/repos.json.lock` altında atomik olarak yazılır. Her profil `repo_dir`, `base_ref`, `default_branch`, `gh_slug` (ayarlıysa `owner/repo`), `gates` (string dizisi), `invariants` (string dizisi) ve `test_isolation` (string) alanlarını içerir. String alanlar 4.096 baytla, diziler her biri 512 baytlık en fazla 16 öğeyle, her profil ise 16.384 baytla sınırlanır.

`prompt_preamble`, `prompt_suffix` ve iş `audit_prompt` metni (ayrıca betik ortam değişkenleri) `{{token}}` yer tutucularını `{{chain_id}}`, `{{step_index}}`, `{{total_steps}}`, `{{job_id}}` ve geçerli adımın depo profili belirteçleri `{{repo.gates}}`, `{{repo.base_ref}}`, `{{repo.default_branch}}`, `{{repo.gh_slug}}`, `{{repo.invariants}}`, `{{repo.test_isolation}}` ile genişletir. Dizi belirteçleri `"\n- "` ve baştaki `"- "` ile birleştirilir (dizi boşsa `""`). Bilinmeyen veya eksik belirteçler olduğu gibi kalır; mevcut prompt'lar etkilenmez.

### Yapılandırılmış handoff zarfı (`klim-handoff`)

Bir zincir içinde çalışan agent'lar, Markdown raporlarının sonuna çevreli (fenced) bir JSON bloğu ekler:

```json
{
  "continue": true,
  "severity": "info|low|medium|high|critical",
  "summary": "Sonraki adım için özlü özet",
  "next_focus": ["Doğrulanacak belirli dosya veya bulgu"],
  "blocker": "",
  "skip": false,
  "data": {}
}
```

Son olmayan adımda `"continue": false` sonraki adımları temiz bir şekilde durdurur (`stop_reason: "stopped_by_handoff"`, kalan adımlar `skipped_by_handoff` olarak işaretlenir); son adımda uyarıyla yok sayılır. Bir adım iş yapmadıysa `"skip": true` kullanın (zincir devam eder). `blocker` 300 baytla, `data` ise `KLIM_HANDOFF_DATA_MAX_BYTES` ile (varsayılan 8192 bayt) sınırlanır; satır içi bağlam taşarsa tam `handoff.json` dosyasına `full_handoff_file` ile işaret edilir. Klim, adım başına yapıları `<data_dir>/chains/<chain_id>/runs/<chain_run_id>/step-NN-<job_id>/{input.json, handoff.json}` altında, koşum özetini ise `manifest.json` + `<data_dir>/chains/<chain_id>/latest.json` içinde saklar. Manifestler her zaman `budget_sec` (yapılandırılan `max_duration_sec`) ve `budget_spent_sec` (`duration_sec` ile aynı yuvarlanmış değer) alanlarını içerir. Bir kesinti (SIGINT/SIGTERM) `status: "aborted"` / `stop_reason: "interrupted"` içeren bir manifest yazar, devam eden adımı `aborted` olarak kaydeder (korunan worktree, dal ve çocuk PID dahil) ve `interrupted` geçmiş satırı ile rapor üretir. `manifest.json` içermeyen koşum dizinleri `klim chains runs` çıktısında `status: "incomplete"` olarak görünür ve `klim gc` tarafından belirli bir süre sonra temizlenir.

`klim chains run <CHAIN_ID> --cleanup[=success|always]`, o koşumun `<data_dir>/worktrees` altındaki korunan worktree'lerini ve oluşturduğu `klim/...` dallarını temizler; çıplak `--cleanup` varsayılan olarak `success` kullanır (yalnızca `status: "ok"` ve `stop_reason` null iken), `always` ise başarısız veya handoff ile durdurulmuş koşumları da temizler (kesintili koşumlarda asla çalışmaz). İstendiğinde manifeste `cleanup` (mod), `cleaned_worktrees`, `cleaned_branches` ve `cleanup_errors` (temizlenmiş; temizlik hataları zincir `status`'unu değiştirmez) eklenir. `--cleanup` verilmediğinde insan okunabilir çıktı, bu tür yapılar varsa tam `klim gc --dry-run` ve `git branch -D <klim/...>` sonraki adım komutlarını yazdırır (`--json` ipucunu atlar).

`klim chains run <CHAIN_ID> --exclusive`, tüm zincir kimlikleri arasında tek koşum kalması için per-chain kilidinden önce `<data_dir>/locks/chains.lock` kilidini alır; çakışma durumunda `ValidationError` (çıkış `2`) ve bekleme veya `--exclusive` olmadan çalışma ipucu verir. `klim locks` aktif ve bayat iş/zincir kilitlerini listeler; `klim locks --prune` yalnızca tutulmayan kilitleri kilit üzerinde `LOCK_EX | LOCK_NB` alarak kaldırır.

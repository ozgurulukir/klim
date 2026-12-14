# Mimari ve tasarım açıklaması

[English](architecture.md) | Türkçe

Klim, tek bir yerel süreçte çalışan minimal bir Ruby uygulamasıdır. Veritabanı veya root yetkisi gerektirmez; tüm iş tanımları, promptlar, betikler, kilitler, raporlar ve koşum geçmişi kullanıcı veri dizini altında dosya tabanlı tutulur.

Bu belge mimari bileşenleri, çalışma akışını, eşzamanlılık modelini, güvenlik sınırlarını ve tasarım ödünleşimlerini açıklar. İşletim adımları [İşletim runbook'u](runbook.md), alan düzeyinde şemalar [API ve veri kontratları](api-and-data-contracts.md) belgesindedir.

## Bileşen haritası

| Bileşen | Dosya | Sorumluluk |
|---|---|---|
| Yapılandırma ve bootstrap | `lib/audit_manager/config.rb` | Tüm `data/` alt yolları, varsayılan salt-okunur denetim promptu ve inline betik şablonu, ilk çalışmada otomatik kurulum. |
| İş deposu | `lib/audit_manager/job_store.rb` | `data/jobs.json` CRUD işlemleri, doğrulama, `data/scripts/<job_id>.sh` yazma/silme ve dosya kilidiyle atomik güncelleme (`tmp` + `rename`). |
| Betik deposu | `lib/audit_manager/script_store.rb` | `data/scripts/*.sh` bağımsız CRUD işlemleri, hazır şablonlar, `chmod 0755` ve `/bin/bash -n` sözdizimi doğrulaması. |
| Geçmiş deposu | `lib/audit_manager/history_store.rb` | `data/history.jsonl` dosyasına kilitli satır ekleme (append) ve dashboard özet metriklerinin hesaplanması. |
| Git denetçisi | `lib/audit_manager/git_inspector.rb` | `Open3.capture3` ile `rev-parse`, `log -1` ve `status --porcelain` çıktılarından `commit` ve `dirty_tree` bilgisini çıkarma. |
| Markdown dönüştürücü | `lib/audit_manager/markdown_renderer.rb` | GFM Markdown içeriğini Kramdown ile HTML'e çevirme, ham HTML etiketlerini metne indirgeme ve tehlikeli URL şemalarını etkisizleştirme. |
| Çalıştırıcı | `lib/audit_manager/runner.rb` | `flock` kilidi, process group ile `timeout_sec` sonlandırması, tarihli `.md` rapor, `latest-<job_id>.md` symlink, `.err.log` ve `history.jsonl` kaydı. |
| CLI giriş noktası | `bin/runner.rb` | Tek iş veya tüm aktif işler için headless çalıştırma ve çıkış kodu bildirimi. |
| Web dashboard | `bin/ui.rb` | Sinatra + Puma ile `127.0.0.1` arayüzü, form yönetimi, toplu/tekil/dry-run tetikleme, rapor görüntüleme, crontab ve log yönetimi. |
| Crontab yöneticisi | `lib/audit_manager/cron_manager.rb` | `bin/setup_cron.sh` ve `crontab -l` çağrılarını `Open3.capture3` ile güvenli sarma. |
| Sistem denetçisi | `lib/audit_manager/system_inspector.rb` | Canlı kilit (`flock`) tespiti, `latest-<job_id>.md` ve `.err.log` çözümlemesi, beyaz listeli log okuma/temizleme. |
| Crontab yardımcısı | `bin/setup_cron.sh` | Mevcut kullanıcının crontab'ına işaretçili blok önizleme, ekleme ve kaldırma. |

## Veri akışı

```mermaid
flowchart LR
  UI["bin/ui.rb (127.0.0.1:4567)"] -->|Process.spawn| Runner["bin/runner.rb"]
  Cron["Kullanici crontab"] -->|zamanlanmis| Runner
  Runner --> Store["JobStore (data/jobs.json)"]
  Runner --> Lock["flock (data/locks/*.lock)"]
  Runner --> Git["GitInspector (Open3)"]
  Runner --> Script["Prompt/Script -> Headless Agent CLI"]
  Script --> Reports["data/reports/*.md & .err.log"]
  Runner --> History["HistoryStore (data/history.jsonl)"]
  UI --> Reports
  UI --> History
  UI --> Store
```

Bir denetim koşumu şu sırayla ilerler:

1. `Runner#run_job`, `JobStore` üzerinden işi okur ve `data/locks/<job_id>.lock` dosyasını `LOCK_EX | LOCK_NB` ile kilitlemeyi dener.
2. Kilit başka bir süreç tarafından tutuluyorsa koşum atlanır ve `status: "skipped_locked"` kaydı `data/history.jsonl` dosyasına eklenir.
3. Kilit alınırsa `GitInspector`, hedef depo dizininde kısa commit hash'i, başlığı ve çalışma ağacının temiz/kirli durumunu okur.
4. `Runner#execute_with_timeout`, betiği argüman dizisiyle (`shell` interpolasyonu olmadan) ve `pgroup: true` ile `repo_dir` dizininde başlatır.
5. `timeout_sec` aşılırsa tüm süreç grubuna `TERM`, 0.5 saniye sonra hâlâ canlıysa `KILL` gönderilir ve durum `timeout` olarak işaretlenir.
6. Standart çıktı boşsa durum, exit kodu, süre ve varsa `stderr` bilgisinden oluşan bir fallback Markdown raporu üretilir.
7. Rapor `audit-<job_id>-YYYYMMDD-HHMMSS.md` olarak kaydedilir, `latest-<job_id>.md` sembolik bağı güncellenir ve `stderr` boş değilse `.err.log` dosyası yazılır.
8. Koşum özeti tek satır JSON olarak `data/history.jsonl` dosyasına eklenir ve kilit serbest bırakılır.

## Eşzamanlılık ve veri bütünlüğü

- **İş bazlı kilit (`flock`):** Her işin ayrı kilit dosyası vardır. Aynı işin iki koşumu çakışmaz; farklı işler birbirini engellemez.
- **Süreç grubu sonlandırma (`pgroup: true`):** İş içinden başlatılan alt süreçler (headless agent CLI veya yardımcı araçlar) timeout anında yetim (orphan) kalmadan birlikte sonlandırılır.
- **Atomik yapılandırma yazımı:** `JobStore#write_jobs!`, `_jobs_store.lock` altında geçici bir dosyaya (`.tmp.<pid>`) yazar ve `File.rename` ile `data/jobs.json` üzerine taşır.
- **Kilitli JSONL ekleme:** `HistoryStore#append`, `history.jsonl` dosyasında `LOCK_EX` alarak birden fazla eşzamanlı işin satırlarını birbirine karıştırmaz.
- **Arayüz bloklamama:** Dashboard'daki "Şimdi Çalıştır" düğmesi `Process.spawn` + `Process.detach` kullanır; HTTP isteği denetim süresince bloklanmaz.

## Güvenlik sınırları

| Tehdit | Önlem | Kaynak |
|---|---|---|
| Ağa açık yönetim paneli | Varsayılan `bind` değeri `127.0.0.1` olarak ayarlanır. | `bin/ui.rb` |
| Komut enjeksiyonu | `Open3.capture3` ve `Open3.popen3` argüman dizisiyle çağrılır; shell string birleştirmesi yoktur. | `lib/audit_manager/git_inspector.rb`, `lib/audit_manager/runner.rb` |
| Path traversal (rapor okuma) | `File.realpath` ile çözümlenen yolun yalnızca izin verilen `report_dir` kökleri altında ve `.md` / `.err.log` uzantılı olması zorunludur; aksi halde HTTP `403` döner. | `bin/ui.rb` |
| Path traversal (`job_id`) | `JOB_ID_REGEX` (`\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z`) dışındaki kimlikler reddedilir. | `lib/audit_manager/job_store.rb` |
| Rapor içinde XSS | `MarkdownRenderer`, `:html_element` düğümlerini düz metne çevirir ve `javascript:`, `vbscript:`, `data:` bağlantılarını `#` ile değiştirir. | `lib/audit_manager/markdown_renderer.rb` |
| Sistem dizinlerine yazma | Tüm çalışma dosyaları `data/` altında tutulur; `setup_cron.sh` yalnızca mevcut kullanıcının `crontab` girdisini günceller. | `lib/audit_manager/config.rb`, `bin/setup_cron.sh` |

## Bilinen ödünleşimler ve sınırlar

- **Kimlik doğrulama yok:** Panel yalnızca `127.0.0.1` üzerinde çalışmak üzere tasarlanmıştır. `AUDIT_UI_HOST=0.0.0.0` ile ağa açılırsa ek ters vekil (reverse proxy) ve kimlik doğrulama gerekir.
- **Inline betikler doğrudan yerel kullanıcı yetkisiyle çalışır:** Web formundan girilen veya `script_path` ile bağlanan betikler, uygulamayı çalıştıran kullanıcının izinleriyle yürütülür. Bu nedenle arayüz yalnızca güvenilen yerel kullanıcıya açık tutulmalıdır.
- **Dosya tabanlı geçmiş:** `HistoryStore#all` tüm `history.jsonl` dosyasını belleğe okur. Çok uzun süreli yüksek frekanslı kullanımda dosya döndürme (rotation) veya arşivleme operatör tarafından yapılmalıdır.
- **Rapor dosya adı çözünürlüğü saniyedir:** `YYYYMMDD-HHMMSS` etiketi nedeniyle aynı işin aynı saniye içinde iki kez tamamlanması (kilit nedeniyle normalde engellenir; farklı süreçlerde nadiren) aynı rapor dosya adını üretebilir.

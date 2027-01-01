---
title: Mimari
description: Bileşenler, çalıştırma modları, flock kilitleme, süreç grubu zaman aşımı ve güvenlik sınırları.
category: Mimari
order: 3
lang: tr
kind: doc
source_doc: docs/architecture.tr.md
---
# Mimari

Klim, headless bir çekirdek (`lib/audit_manager/`) ve isteğe bağlı Sinatra + Puma Web UI (`bin/ui.rb`) olarak ayrılmış, tek kullanıcılı ve yerel-öncelikli bir Ruby uygulamasıdır.

## Temel Bileşenler

- **`Platform` (`lib/audit_manager/platform.rb`):** İşletim sistemini (`:linux`, `:macos`, `:windows`) algılar ve kullanıcı veri dizinini çözer (`KLIM_DATA_DIR` > XDG / Application Support / LocalAppData).
- **`I18n` (`lib/audit_manager/i18n.rb`, `locales/*.yml`):** Bağımlılıksız yerelleştirme; İngilizce (`en`) kanonik varsayılan, Türkçe (`tr`) ikincil dildir.
- **`Config` (`lib/audit_manager/config.rb`):** Veri dizini yolları ve idempotent ilk çalıştırma dizin / boş depo bootstrap'ı (`jobs.json`) için tek kaynak.
- **`JobStore`, `PromptStore` ve `ChainStore` (`lib/audit_manager/job_store.rb`, `prompt_store.rb`, `chain_store.rb`):** Depo kilitleriyle korunan atomik yazma (`tempfile` + `File.rename`).
- **`AgentRegistry` (`lib/audit_manager/agent_registry.rb`):** `agy`, `claude`, `codex`, `opencode`, `gemini` ve `custom` için kanonik komut oluşturucu ve `PATH`/`PATHEXT` binary çözücüsü.
- **`Runner`, `WorktreeManager` ve `ChainRunner` (`lib/audit_manager/`):** `prompt` işlerini doğrudan Ruby içinde (çapraz platform, Bash gerektirmeden), `inline`/`file` betiklerini ise argüman dizisiyle (`Open3.popen3`) çalıştırır; iş/zincir bazlı non-blocking `flock` ve süreç grubu zaman aşımı uygular, `worktree_write` değişikliklerini `klim/<job>/<ts>` dalında izole eder ve zincir adımları arasında `klim-handoff` zarfı aktarır.
- **`Scheduler` (`lib/audit_manager/scheduler.rb` facade + `lib/audit_manager/scheduler/` modülleri):** `cron_parser.rb`, `unified_diff.rb` ve platform backend'lerini (`crontab_backend.rb`, `launchd_backend.rb`, `task_scheduler_backend.rb`) birleştirerek Linux'ta `crontab`, macOS'ta `~/Library/LaunchAgents` `launchd` plist'leri ve Windows'ta `schtasks.exe` hedefleyen kullanıcı seviyesi zamanlayıcıyı yönetir.
- **`CLI` ve `Completions` (`lib/audit_manager/cli.rb`, `cli_commands.rb`, `cli_chain_commands.rb`, `completions.rb`):** `--json` çıktılı headless komut yönlendiricisi ve dinamik kabuk tamamlamaları (`bash`, `zsh`, `fish`, `pwsh`).
- **Web UI (`DashboardApp`, `lib/audit_manager/web/dashboard_app.rb`; `AuditManager::Web::Server.build_app` ile `config.ru` üzerinden, `bin/ui.rb` tarafından başlatılır):** `lib/audit_manager/web/routes/*`, `lib/audit_manager/web/helpers/*` ve `lib/audit_manager/web/middleware/*` altında bölünmüş, `MarkdownRenderer` HTML/URL temizliği ve `File.realpath` rapor yolu korumaları içeren, yalnızca loopback (`127.0.0.1:4567`) üzerinde dinleyen isteğe bağlı web paneli. `public/js/*` ve `public/css/*` (`public/style.css` içinde cascade sırasına göre import edilir), bundler kullanılmadan `views/layout.erb` içinden sırayla yüklenir.

## Çalıştırma Modları (`source_type`): Ne Zaman Betik Gerekir?

Çoğu iş için betik yazmanız **gerekmez**. Klim üç açık mod sunar:

| Mod (`source_type`) | Saklanan betik | Ne zaman kullanılır? | Çapraz platform |
|---|---|---|---|
| `prompt` *(varsayılan, önerilen)* | Yok (`script_path: null`) | Standart agent görevleri. Klim Git bağlamını toplar ve seçili agent'ı doğrudan Ruby ile çağırır. | Linux, macOS, Windows (Bash gerekmez) |
| `inline` | `<data_dir>/scripts/inline/<job_id>.sh` (POSIX) / `.ps1` (Windows) | Yalnızca tek bir işe özgü ön/son işlem, koşullu kontrol veya özel sarmalayıcı akış gerektiğinde. | `Config.default_script_ext` uzantısı: POSIX'te `.sh`, Windows'ta `.ps1` |
| `file` | Mevcut herhangi bir betik yolu | Birden fazla işte paylaşılan veya bir repoda/kütüphanede tutulan betikler (`.sh`, `.ps1`, `.bat`, `.cmd`). | Linux/macOS (`.sh`), Windows (`.ps1` için `pwsh`, `.bat`/`.cmd` için `cmd.exe`, `.sh` için `bash`) |

**Betik kontratı (`inline` ve `file`):**

- Çalışma dizini (`cwd`) olarak hedef `repo_dir` kullanılır.
- İş bağlamı ortam değişkenleriyle aktarılır (`AUDIT_JOB_ID`, `AUDIT_REPO_DIR`, `AUDIT_AGENT_TYPE`, `AUDIT_AGENT_BIN`, `AUDIT_PROMPT` ve ilgili alanlar; bkz. [Yapılandırma Referansı](/tr/docs/configuration/)).
- `stdout` çıktısı Markdown raporu olarak kaydedilir; `stderr` boş değilse `.err.log` dosyasına yazılır; çıkış kodu `0` ise durum `ok` olur.
- **Güvenilen sarmalayıcılar.** Klim, betiği çağırmadan önce işin `agent_args` değerini Ruby tarafında (`AgentRegistry.validate_agent_args!`) doğrular; bu nedenle gönderilen betikler (`bin/default_agent_runner.sh`, `bin/default_agent_runner.ps1`, `examples/sample_file_audit.sh`) yasaklı/tehlikeli bayrak listesini **yeniden uygulamaz**. İşleri `klim run` / `bin/runner.rb` üzerinden çalıştırın (doğrulama oradadır); gönderilen bir betiğe güvenilmeyen `AUDIT_AGENT_ARGS` değerini doğrudan geçirmeyin. Betikler `--` karşısında güvenli şekilde durur ve tehlikeli bir bayrak hem izolasyon varsayılanını bastırır hem de agent'a ulaşır. Yazdığınız **özel** `inline`/`file` betikleri de aynı şekilde sizin sorumluluğunuzdadır: `AUDIT_AGENT_ARGS` değerini ham olarak alır ve değer güvenilir değilse doğrulamalıdır.

## Eşzamanlılık ve Zaman Aşımı Modeli

1. Bir işi çalıştırmadan önce `Runner#run_job`, `<data_dir>/locks/jobs/<job_id>.lock` üzerinde `File::LOCK_EX | File::LOCK_NB` kilidi alır ve kilitlenen inode'un hâlâ bu yoldaki dosya olduğunu doğrular. Başka bir koşum kilidi tutuyorsa `history.jsonl` dosyasına `skipped_locked` kaydı ekler ve temiz çıkar.
2. Alt süreçler kabuk interpolasyonu olmadan (`Open3.popen3`) kendi süreç grubunda başlatılır (POSIX'te `pgroup: true`, Windows'ta `new_pgroup: true`).
3. Zaman aşımında POSIX `-pid`'e `SIGTERM` ardından `SIGKILL` gönderir; Windows `taskkill /T /F /PID <pid>` çağırır.

## Güvenlik Sınırları

- Yalnızca kullanıcı seviyesindedir: `/etc`, `/var/log`, `/usr/local/bin` veya sistem zamanlayıcılarına asla yazmaz.
- Web UI varsayılan olarak `127.0.0.1` adresine bağlanır (uzak erişime açık değildir).
- `GET /reports`, `File.realpath` ile yapılandırılmış rapor dizinleri içinde kalmayı ve `.md` / `.err.log` uzantılarını zorunlu kılar.
- `MarkdownRenderer`, ham HTML'i temizler ve güvenli olmayan URL şemalarını (`javascript:`, `data:` vb.) engeller.

---
title: Runbook
description: Tanılama, kullanıcı seviyesi zamanlayıcı yönetimi, sorun giderme ve agent güven izinleri.
category: Operasyon
order: 6
lang: tr
kind: doc
source_doc: docs/runbook.tr.md
---
# Runbook

## Tanılama

Yeni bir makine kurarken veya sorun giderirken önce `klim doctor` çalıştırın:

```bash
klim doctor
klim doctor --json
```

OS/platform, Ruby sürümü, veri dizini yazılabilirliği, Git binary yolu, yerel zamanlayıcı backend'i ve kurulu headless agent'ları kontrol eder.

## Kullanıcı Seviyesi Zamanlamaları Yönetme

Klim, root yetkisi olmadan işletim sisteminin yerel kullanıcı zamanlayıcısını kullanır:

- **Linux:** Kullanıcı `crontab`'ı (`# BEGIN KLIM MANAGED BLOCK`)
- **macOS:** `~/Library/LaunchAgents/io.klim.<job_id>.plist` (`launchctl`)
- **Windows:** Windows Görev Zamanlayıcısı (`schtasks.exe` ile `\Klim\klim-job-<job_id>` ve `\Klim\klim-chain-<chain_id>`)

```bash
klim schedule preview
klim schedule install
klim schedule status
klim schedule remove
```

## Sorun Giderme

- **İş `skipped_locked` ile çıkıyor:** Aynı `job_id` için başka bir koşum `<data_dir>/locks/<job_id>.lock` kilidini tutuyor. Bitmesini bekleyin.
- **İş `timeout` ile çıkıyor:** `timeout_sec` değerini (varsayılan `300`) `klim jobs update <job_id> --timeout <sec>` veya `klim ui` üzerinden artırın.
- **Agent binary bulunamadı (`exit_code: 127`):** `klim agents` ile `PATH` çözümlemesini kontrol edin veya `--bin /tam/yol/agent` belirtin.
- **Windows'ta çıplak `.cmd`/`.bat` agent başarısız oluyor (`exit_code: 2`):** Yanında `.ps1` olmayan çıplak `.cmd`/`.bat` sarmalayıcıları kapalı hata verir; eşdeğer `.ps1`, yerel `.exe` veya doğrudan giriş noktasını kullanın.
- **stderr çıktısını inceleme:** `<data_dir>/reports/audit-<id>-<timestamp>.err.log` dosyasını veya `klim ui` içindeki `stderr` bağlantısını açın.
- **Bayat worktree dizinleri:** Önizleme için `klim gc --dry-run`, temizlik için `klim gc` çalıştırın. Aktif kilitler ve commit edilmiş `klim/...` dalları korunur.
- **`fatal: this operation must be run in a work tree`:** Hedef depoda `core.bare=true` ayarlıdır. Yanlışlıkla ayarlanmış bir checkout ise `git config --local core.bare false` ile düzeltin.

## Kesinti davranışı

Bir iş veya zincir adımı sırasında gelen tek bir `SIGINT`/`SIGTERM` çocuk süreç grubunu sonlandırır, `interrupted` raporu ve geçmiş satırı yazar, zincir için `aborted` manifest (`stop_reason: "interrupted"`) kaydeder. Sinyal, Runner raporunu tamamladıktan sonra gelirse tamamlanan adım gerçek durumunu korur; kalan adımlar `skipped` olarak işaretlenir.

## Headless agent harici dizin ve güven izinleri

Takip işleri ve zincir adımları, headless agent'tan `<data_dir>/reports/` altındaki önceki bir raporu okumasını isteyebilir. Sandbox kullanan agent'lar etkileşimli onay olmadığında bu okumayı otomatik reddedebilir.

**En az yetki (least-privilege)** ilkesiyle yalnızca Klim rapor dizinine izin verin:

| Agent | CLI bayrağı (`--args`) | Kalıcı yapılandırma / ortam değişkeni |
|---|---|---|
| `agy` | *(yok — yapılandırma kullanın)* | `--settings <json-veya-dosya>` (oturum bazlı; `<reports_dir>` okuma izni, `agent_args` dışında) |
| `claude` | *(yok — yapılandırma kullanın)* | `~/.claude/settings.json` içinde `permissions.additionalDirectories` |
| `opencode` | *(`opencode.json` üzerinden)* | `~/.config/opencode/opencode.json` içinde `<reports_dir>/*` için `external_directory` (`edit` kapalı) |
| `gemini` | `--include-directories <reports_dir>` | `GEMINI_CLI_TRUST_WORKSPACE=true` veya `~/.gemini/trustedFolders.json` |
| `codex` | *(yok — yapılandırma kullanın)* | Codex sandbox/profil yapılandırması |

> [!IMPORTANT]
> Klim dizin geçersiz kılma (`--add-dir`, `--dir`, `-C`, `--cd`, `--cwd`, `--workdir`, `--project-dir`) ve izin/yapılandırma bayraklarını (`--settings`, `--allowedTools`, `--permission-mode`, `--approval-mode`, `--mode`, `--full-auto`, `--no-sandbox`) `agent_args` içinde reddeder. `read_only` modunda her agent'ın salt-okunur davranışını sabitler (`codex -s read-only`, `claude --permission-mode dontAsk`, `gemini --approval-mode default`, `agy` için `write_file(*)` reddeden `--settings`).

> [!NOTE]
> Agent CLI bayrakları ve izin adları sürümler arasında sık değişir. Değişiklik yapmadan önce mutlaka `<agent> --help` çıktısını ve ilgili agent'ın güncel resmi dokümantasyonunu doğrulayın.

---
title: Runbook
description: Tanılama, kullanıcı seviyesi zamanlayıcı yönetimi, sorun giderme ve agent güven izinleri.
category: Operasyon
order: 7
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

### Cron saat dilimi

Cron ifadeleri **ana makinenin yerel saat diliminde** değerlendirilir, UTC'de değil: kullanıcı `crontab`'ı, macOS launchd `StartCalendarInterval` ve Windows Görev Zamanlayıcısı `/ST` tümü yerel sistem saatini varsayılan kabul eder; Klim `TZ` veya `CRON_TZ` ayarlamaz ve UTC dönüşümü yapmaz. Yaz saati uygulaması yerel koşumları kaydırır.

Platform notları: kullanıcı crontab'ında yönetilen bloğun *üstüne* eklenen bir `CRON_TZ` / `TZ` satırı `klim schedule install` sonrasında korunur (tüm kullanıcı crontab'ını etkiler); macOS launchd plist dosyasında saat dilimi anahtarı yoktur; Windows `schtasks /Create ... /ST HH:MM` yerel makine saatini kullanır.

`klim schedule preview`, UTC dönüşümü olmadan (`0 2 * * *` için yerel 02:00) tam yerel zamanlama çıktısını gösterir:

```text
# Linux (kullanıcı crontab'ı)
# BEGIN KLIM MANAGED BLOCK
0 2 * * * '<data_dir>/cron-run.sh' 'run' 'nightly-audit' >> '<data_dir>/logs/cron.log' 2>&1
# END KLIM MANAGED BLOCK

# macOS (launchd plist)
<key>StartCalendarInterval</key>
<dict>
      <key>Minute</key>
      <integer>0</integer>
      <key>Hour</key>
      <integer>2</integer>
</dict>

# Windows (Görev Zamanlayıcısı)
schtasks /Create /F /TN '\Klim\klim-job-nightly-audit' /TR '<data_dir>\...\cron-run.cmd' /SC DAILY /ST 02:00
```

## Sorun Giderme

- **İş `skipped_locked` ile çıkıyor:** Aynı `job_id` için başka bir koşum `<data_dir>/locks/jobs/<job_id>.lock` kilidini tutuyor. Bitmesini bekleyin veya çalışan süreçleri kontrol edin.
- **Bayat koşum kilitlerini inceleme veya temizleme:** `<data_dir>/locks/jobs/` ve `<data_dir>/locks/chains/` altındaki aktif ve bayat `<job_id>.lock` / `<chain_id>.lock` dosyalarını görmek için `klim locks` (veya `klim locks --json`) çalıştırın; `klim status` ayrıca `Active Runs: N` (ve `--json` ile `active_runs`) bildirir. Sert öldürme sonrası kalan tutulmayan kilitler `Stale Locks` altında görünür; `klim locks --prune` doğrulanmış inode üzerinde `LOCK_EX | LOCK_NB` alarak yalnızca bu tutulmayan kilitleri kaldırır, aktif veya okunamayan/bilinmeyen kilitlere asla dokunmaz (kaldırılamayanlar atlanan olarak raporlanır). Dahili `_*.lock`, `chains.lock`, `chains.json.lock`, `repos.json.lock` ve `log-*.lock` dosyaları yok sayılır.
- **Zincir koşumu `--exclusive` ile reddediliyor:** `klim chains run <id> --exclusive`, per-chain kilidinden önce `<data_dir>/locks/chains.lock` kilidini `LOCK_EX` ile tutar; normal koşumlar `LOCK_SH` tutar ve çakışmada `skipped_locked` döndürür. Başka bir zincir koşumu global kilidi tutuyorsa `--exclusive` komutu `2` ile çıkar ve bekleme veya `--exclusive` olmadan çalışma ipucu verir. Çalıştırmadan önce `klim chains validate <id>` (veya `--file <aday.json> [--check-refs]`, create/update üzerinde `--strict`) ile salt okunur adıma yazma talimatı, PR yazarı eksikliği, strict handoff açığı, devre dışı işler, cron çakışması ve çözümlenemeyen `base_ref` sorunlarını yakalayabilirsiniz. Zamanlanmış zincir komutları `--exclusive` iletmediğinden `cron_overlap` ipucu `--exclusive` yerine cron zamanlamalarını aralıklandırmayı veya harici bir sıralama koşucusu kullanmayı önerir.
- **İş `timeout` ile çıkıyor:** İşin `timeout_sec` değerini (varsayılan `300` saniye) önce `--dry-run --json` ile önizleyip `klim jobs update <job_id> --timeout <sec>` komutuyla veya `klim ui` içindeki iş düzenleme formundan artırın ya da prompt kapsamını daraltın.
- **Agent binary bulunamadı (`exit_code: 127`):** `PATH` çözümlemesini görmek için `klim agents` çalıştırın veya işte `--bin /tam/yol/agent` belirtin.
- **Windows'ta çıplak `.cmd`/`.bat` agent başarısız oluyor (`exit_code: 2`):** Yanında eşdeğer bir `.ps1` dosyası olmayan `.cmd`/`.bat` sarmalayıcıları, `cmd.exe` çok satırlı prompt'ları veya satır sonu, tırnak, `%`, `!` gibi karakterleri güvenli biçimde taşıyamadığı için kapalı hata (fail closed) verir. `AUDIT_AGENT_BIN` (veya `--bin`) değerini eşdeğer bir `.ps1` sarmalayıcısına (npm/pnpm `.cmd` dosyasının yanına bir tane kurar), yerel bir `.exe` dosyasına veya doğrudan asıl giriş noktasına yönlendirin.
- **stderr çıktısını inceleme:** `<data_dir>/reports/audit-<id>-<timestamp>.err.log` dosyasını kontrol edin veya `klim ui` içinde `stderr` bağlantısını açın (başarısız worktree finalize commit'lerinin tam git çıktısı burada kesilmeden saklanır).
- **Bayat worktree dizinleri:** Kesintiye uğrayan koşumlar `<data_dir>/worktrees/` altında geçici dizin bırakabilir. Önizleme için `klim gc --dry-run`, temizlik için `klim gc` çalıştırın; aktif iş/zincir kilitleri ve `klim/...` branch'leri korunur. `klim gc` worktree dizinlerini tamamen siler; bu nedenle yalnızca korunan `klim/...` branch'lerinde commit edilmiş değişiklikler kalır, bayat veya korunmuş worktree'lerdeki commit edilmemiş değişiklikler kaybolur. Manifesti olmayan girdiler (manifest öncesi eski worktree'ler dahil) bilinmeyen olarak atlanır ve elle temizlik gerektirir. `<data_dir>/chains/<id>/runs/` altındaki manifestsiz zincir koşum dizinleri `klim chains runs` çıktısında `incomplete` olarak görünür ve 5 dakikalık bekleme süresi dolduğunda `klim gc` ile temizlenir (aktif zincir kilitlerine dokunulmaz).
- **`fatal: this operation must be run in a work tree`:** Hedef depoda `core.bare=true` ayarlı. Yol bir `.git` girdisi içeriyorsa (yanlışlıkla ayarlanmış normal bir checkout), depoda `git config --local core.bare false` komutunu çalıştırıp koşumu yeniden deneyin. `.git` girdisi yoksa yol gerçek bir bare depodur (örneğin `git init --bare` ile oluşturulmuş); Klim buradan worktree oluşturamaz, `repo_dir` değerini çalışma ağacı olan normal bir clone veya checkout'a yönlendirin.
- **Headless agent depo dışındaki raporları okumayı reddediyor (`external_directory` / workspace trust):** Aşağıdaki [Headless agent harici dizin ve güven izinleri](#headless-agent-harici-dizin-ve-güven-izinleri) bölümüne bakın.

## Kesinti davranışı

Bir iş veya zincir adımı sırasında gelen tek bir SIGINT/SIGTERM çocuk süreç grubunu sonlandırır,
`interrupted` raporu ve geçmiş satırı yazar, zincir için `aborted` manifest
(`stop_reason: "interrupted"`) kaydeder. Sinyal, Runner raporunu ve geçmiş satırını tamamladıktan
sonra ancak handoff zarfı veya son manifest yazımı sırasında gelirse, tamamlanan adım gerçek
`status`, `run_id` ve `report_file` değerlerini korur; kalan adımlar `skipped` olarak işaretlenir.

İki dar durum kabul edilmiş davranış olarak değerlendirilir, hata değildir:

- **Unwind sırasında tekrar sinyal:** `manifest.json` yazıldıktan sonra ancak `latest.json`
  güncellenmeden önce ikinci bir Ctrl-C gelirse `latest.json` önceki koşumu gösterebilir.
  `klim chains runs` doğrudan `manifest.json` okuduğu için `aborted` koşumu yine görünür; sonraki
  tamamlanan koşum `latest.json` değerini yeniler. Çocuk süreç grubunun KILL aşaması, ikinci sinyal
  bekleme süresini kesse de çalışır.
- **Son manifest yazımında kesinti:** Tüm adımlar başarıyla bittiği halde `persist_manifest`
  tamamlanmadan SIGINT gelirse koşum `aborted` kaydedilir ancak tüm adım sonuçları korunur. Sinyal,
  tamamlanmanın onaylanmasından önce gelmiştir.

## Headless agent harici dizin ve güven izinleri

Takip (follow-up) işleri ve zincir adımları, headless agent'tan `<data_dir>/reports/` altındaki önceki bir raporu (hedef depo veya izole worktree dışındaki bir yolu) okumasını isteyebilir. Headless koşumlarda etkileşimli onay istemi bulunmadığından, sandbox kullanan agent'lar bu okumayı otomatik reddedebilir (örneğin `permission requested: external_directory (...); auto-rejecting`).

Klim tasarım gereği agent yapılandırma dosyalarınıza asla dokunmaz. **En az yetki (least-privilege)** ilkesiyle yalnızca Klim rapor dizinine (Linux'ta varsayılan `~/.local/share/klim/reports`, macOS'ta `~/Library/Application Support/klim/reports`, Windows'ta `%LOCALAPPDATA%\klim\reports`) izin verin:

| Agent | CLI bayrağı (`Extra CLI Args` / `--args`) | Kalıcı yapılandırma / ortam değişkeni |
| --- | --- | --- |
| `agy` | *(yok — aşağıdaki yapılandırmayı kullanın)* | `--settings <json-veya-dosya>` (oturum bazlı; `<reports_dir>` için okuma izni) (agent_args dışında) |
| `claude` | *(yok — aşağıdaki yapılandırmayı kullanın)* | `~/.claude/settings.json` içinde `permissions.additionalDirectories` |
| `opencode` | *(`opencode.json` üzerinden yapılandırılır)* | `~/.config/opencode/opencode.json` içinde `<reports_dir>/*` için `external_directory` izni (yazma/`edit` kapalı tutularak) |
| `gemini` | `--include-directories <reports_dir>` | `GEMINI_CLI_TRUST_WORKSPACE=true` veya `~/.gemini/trustedFolders.json` |
| `codex` | *(yok — aşağıdaki yapılandırmayı kullanın)* | Codex sandbox/profil yapılandırması |

> [!IMPORTANT]
> Klim, bir agent'ın çalışma dizinini, izinlerini veya sandbox'ını genişletebileceği için `agent_args` içinde dizin geçersiz kılma bayraklarını (`--add-dir`, `--dir`, `-C`, `--cd`, `--cwd`, `--workdir`, `--project-dir`) ve izin/yapılandırma geçersiz kılma bayraklarını (`--settings`, `--allowedTools`, `--permission-mode`, `--approval-mode`, `--mode`, `--full-auto`, `--no-sandbox` dahil) reddeder. Uzun bayrak kontrolleri büyük/küçük harf ve alt çizgi duyarsızdır; kısa bayraklar agent bazlıdır: `-c` `codex` için reddedilir (`--config`) ancak `claude`/`agy`/`opencode` için `--continue` olarak izinlidir; `-a` ve `-p`/`--profile` `codex` için, uzun `--sandbox` tüm agent'lar için, kısa `-s` sandbox geçersiz kılmaları ise `codex`/`claude`/`agy` için reddedilirken `gemini`/`opencode` için izinlidir. Rapor dizinine erişimi `--add-dir` ile değil, yukarıdaki kalıcı yapılandırma ile (veya `agy`'yi `agent_args` dışında doğrudan çalıştırırken oturum bazlı `--settings` ile) verin. `read_only` modunda Klim ayrıca her agent'ın salt-okunur davranışını sabitler: `codex -s read-only`, `claude --permission-mode dontAsk`, `gemini --approval-mode default` ve salt-okunur anahtarı olmayan `agy` için `write_file(*)` yazmasını reddeden `--settings`.

> [!NOTE]
> Agent CLI bayrakları, izin adları ve yapılandırma şemaları sürümler arasında sık değişir. Değişiklik yapmadan önce mutlaka `<agent> --help` çıktısını ve ilgili agent'ın güncel resmi dokümantasyonunu doğrulayın.

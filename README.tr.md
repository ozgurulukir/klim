# Klim

[![Gem Version](https://img.shields.io/gem/v/klim.svg)](https://rubygems.org/gems/klim)
[![Gem Downloads](https://img.shields.io/gem/dt/klim.svg)](https://rubygems.org/gems/klim)
[![CI](https://github.com/ozgurulukir/klim/actions/workflows/ci.yml/badge.svg)](https://github.com/ozgurulukir/klim/actions/workflows/ci.yml)
[![Ruby >= 3.1](https://img.shields.io/badge/Ruby-%3E%3D%203.1-CC342D.svg)](https://www.ruby-lang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![skills.sh](https://img.shields.io/badge/skills.sh-ozgurulukir%2Fklim-000000.svg)](https://skills.sh/ozgurulukir/klim)

[English](README.md) | Türkçe

Yerel Git ve kod depolarında headless coding agent CLI'ları (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) ile periyodik işler ve salt-okunur denetimler çalıştıran, çıktıları kullanıcı veri dizininde saklayan ve sonuçları `127.0.0.1:4567` üzerinde tek bir yerel dashboard'dan izleyen kullanıcı seviyesi Ruby uygulaması. Root yetkisi veya sistem dizinleri (`/etc`, `/var/log`, `/usr/local/bin`) kullanılmaz.

> [!NOTE]
> Tüm çalışma verisi (`jobs.json`, `prompts.json`, `chains.json`, `chains/`, `scripts/`, `reports/`, `locks/`, `logs/`, `history.jsonl`) işletim sisteminin standart kullanıcı veri dizininde tutulur (Linux: `$XDG_DATA_HOME/klim` veya `~/.local/share/klim`, macOS: `~/Library/Application Support/klim`, Windows: `%LOCALAPPDATA%\klim`). `KLIM_DATA_DIR` veya `AUDIT_DATA_DIR` ile özelleştirilebilir.

## Hızlı kurulum ve başlatma

```bash
# Yerel geliştirme
bundle install
bundle exec ruby test/audit_manager_test.rb
bundle exec bin/klim status
bundle exec bin/klim ui

# Ruby gem olarak derleme ve kurulum
gem build klim.gemspec
gem install ./klim-0.1.0.gem
klim --help
```

Dashboard `http://127.0.0.1:4567` adresinde açılır (varsayılan dil İngilizce `en`; topbar'daki `EN / TR` seçicisi veya `KLIM_LANG=tr` ile Türkçe açılır). İlk çalıştırmada kullanıcı veri dizininde salt-okunur örnek iş (`sample-local-audit`, `source_type: "prompt"`) ve 4 yeniden kullanılabilir prompt otomatik oluşturulur.

## Temel özellikler

- **Headless CLI ve shell completion (`bin/klim`):** Web arayüzü olmadan tüm iş, zincir, prompt, agent, geçmiş, rapor ve zamanlayıcı yönetimi (`klim run`, `jobs`, `chains`, `prompts`, `agents`, `status`, `history`, `reports`, `cron`, `--json`, `--dry-run`) ile `bash`, `zsh`, `fish` ve `pwsh` (PowerShell) için dinamik tab tamamlama (`klim completion <shell>`).
- **Lineer İş Zincirleri (`klim chains` & `klim-handoff`):** Mevcut işleri sıralı olarak bağlayarak (örn. Denetim → 2. Görüş → Aksiyon Planı) farklı agent'lar arasında yapılandırılmış `klim-handoff` JSON çıktısı aktarır; her koşum için izole `chains/<id>/runs/<run_id>/step-NN-<job_id>/{input.json, handoff.json}` kaydı tutar, `best_effort`/`strict` doğrulama, `continue: false` ile erken durdurma ve zincir bazlı zamanlama destekler.
- **Headless çalıştırıcı (`bin/runner.rb`) & izole `worktree_write`:** İş bazlı `flock` kilidi (`skipped_locked`), süreç grubu tabanlı `timeout_sec` sonlandırması (`timeout`), argüman dizisiyle shell'siz çalıştırma, varsayılan `read_only` modu ve opsiyonel `worktree_write` (izole `klim/<job>/<ts>` Git worktree branch'inde değişiklik + yerel commit + rapor `Worktree Summary` + geçici klasör temizliği, asla push yok), tarihli `.md` raporları, `latest-<job_id>.md` ve `.err.log`.
- **Yerel dashboard (`bin/ui.rb`):** Sinatra + Puma tabanlı `127.0.0.1` arayüzü; çoklu headless agent seçimi, İş/Zincir/Prompt/Betik formlarında yerel agent ile **AI Taslak (Otomatik Doldurma)**, İş Zincirleri (`/chains`), Rapor Arşivi (`/reports`) ve rapor içi takip işi/zinciri bağlantıları, Sistem Tanılama (`/system`), Prompt & Betik Kütüphaneleri, canlı çalışıyor göstergesi, filtrelenebilir/sayfalı koşum geçmişi, güvenli HTML/`?view=raw`/`stderr` rapor görüntüleme, kullanıcı zamanlayıcı yönetimi (`/cron`) ve log görüntüleme (`/logs`).
- **Çoklu platform zamanlayıcı (`klim schedule` / `klim cron` / `/cron`):** Yalnızca kullanıcı seviyesinde çalışır: Linux'ta user `crontab`, macOS'ta `~/Library/LaunchAgents` (`launchd`), Windows'ta `schtasks.exe` (Task Scheduler).

## Agent Skills (`skills.sh`)

Coding agent uygulamalarının (Claude Code, OpenCode, Codex, Cursor, Antigravity vb.) `klim`'i headless olarak kullanabilmesi için [agentskills.io](https://agentskills.io) uyumlu skilleri kurun:

```bash
# Mevcut projeye kur
npx skills add ozgurulukir/klim

# Veya tüm projeler için global kur
npx skills add ozgurulukir/klim -g

# Yalnızca tek bir skill kur
npx skills add ozgurulukir/klim --skill klim
```

Dahil edilen skiller:
- `klim` (`skills/klim/SKILL.md`): Uçtan uca headless CLI kullanımı (`doctor`, `jobs`, `prompts`, `run`, `reports`, `history`, `--json`, `--dry-run`).
- `klim-scheduling` (`skills/klim-scheduling/SKILL.md`): Kullanıcı seviyesinde çapraz platform zamanlama (`crontab`, `launchd`, `schtasks`) ve sorun giderme.

## Dokümantasyon

Dokümantasyon Diátaxis yapısını izler (kanonik İngilizce ve `*.tr.md` Türkçe çeviriler):

| Tür | Türkçe | English | Amaç |
|---|---|---|---|
| Hızlı başlangıç (Tutorial) | [docs/getting-started.tr.md](docs/getting-started.tr.md) | [docs/getting-started.md](docs/getting-started.md) | Kurulumdan ilk işe ve rapora adım adım rehber |
| Mimari (Explanation) | [docs/architecture.tr.md](docs/architecture.tr.md) | [docs/architecture.md](docs/architecture.md) | Bileşenler, çalıştırma modları (`prompt`/`inline`/`file`), `flock`/timeout ve güvenlik |
| Kontratlar (Reference) | [docs/api-and-data-contracts.tr.md](docs/api-and-data-contracts.tr.md) | [docs/api-and-data-contracts.md](docs/api-and-data-contracts.md) | CLI komutları, çıkış kodları, HTTP uç noktaları ve JSON/JSONL şemaları |
| Yapılandırma (Reference) | [docs/config-reference.tr.md](docs/config-reference.tr.md) | [docs/config-reference.md](docs/config-reference.md) | Ortam değişkenleri, betik değişkenleri ve kullanıcı veri dizini düzeni |
| Runbook (How-to) | [docs/runbook.tr.md](docs/runbook.tr.md) | [docs/runbook.md](docs/runbook.md) | Tanılama, kullanıcı zamanlayıcı yönetimi ve sorun giderme |

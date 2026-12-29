# Klim

[![Gem Version](https://img.shields.io/gem/v/klim.svg)](https://rubygems.org/gems/klim)
[![Gem Downloads](https://img.shields.io/gem/dt/klim.svg)](https://rubygems.org/gems/klim)
[![CI](https://github.com/ozgurulukir/klim/actions/workflows/ci.yml/badge.svg)](https://github.com/ozgurulukir/klim/actions/workflows/ci.yml)
[![Ruby >= 3.2](https://img.shields.io/badge/Ruby-%3E%3D%203.2-CC342D.svg)](https://www.ruby-lang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![skills.sh](https://img.shields.io/badge/skills.sh-ozgurulukir%2Fklim-000000.svg)](https://skills.sh/ozgurulukir/klim)

[English](README.md) | Türkçe

Yerel Git ve kod depolarında headless coding agent CLI'ları (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`) ile periyodik işler ve salt-okunur denetimler çalıştıran, çıktıları kullanıcı veri dizininde saklayan ve sonuçları `127.0.0.1:4567` üzerinde tek bir yerel dashboard'dan izleyen kullanıcı seviyesi Ruby uygulaması. Root yetkisi veya sistem dizinleri (`/etc`, `/var/log`, `/usr/local/bin`) kullanılmaz.

> [!NOTE]
> Tüm çalışma verisi (`jobs.json`, `prompts.json`, `chains.json`, `chains/`, `worktrees/`, `worktree_meta/`, `scripts/`, `reports/`, `locks/`, `logs/`, `history.jsonl`) işletim sisteminin standart kullanıcı veri dizininde tutulur (Linux: `$XDG_DATA_HOME/klim` veya `~/.local/share/klim`, macOS: `~/Library/Application Support/klim`, Windows: `%LOCALAPPDATA%\klim`). `KLIM_DATA_DIR` ile özelleştirilebilir.

## Hızlı kurulum ve başlatma

```bash
# RubyGems üzerinden kurulum
gem install klim
klim doctor
klim --help

# Veya kaynaktan çalıştırma
bundle install
bundle exec ruby test/audit_manager_test.rb
bundle exec exe/klim status
bundle exec exe/klim ui
```

Dashboard `http://127.0.0.1:4567` adresinde açılır (varsayılan dil İngilizce `en`; topbar'daki `EN / TR` seçicisi veya `KLIM_LANG=tr` ile Türkçe açılır). İlk çalıştırmada `Config#bootstrap!` boş `jobs.json`, `PromptStore#bootstrap!` boş `prompts.json` dosyalarını kullanıcı veri dizininde oluşturur; `chains.json` ise ilk zincir kaydedildiğinde oluşturulur; böylece yalnızca açıkça tanımladığınız promptlar ve işler çalışır.

> [!NOTE]
> Ne prompt kütüphanesi ne de örnek zincir/iş JSON'u gönderilir: `data/` gitignore kapsamındadır ve gem'e dahil edilmez. Desen rehberi düz metin dokümanlarda ve adım listelerinde yaşar; bkz. [CONTRIBUTING.md](CONTRIBUTING.md#no-prompt-library-or-example-json-assets).

## Ekran görüntüleri

![Klim Çoklu Repo İş Paneli](docs/screenshots/dashboard.png)

<details>
<summary>Diğer ekran görüntüleri (Zincirler, Rapor Arşivi, Markdown Rapor)</summary>

### İş zincirleri

![Klim İş Zincirleri](docs/screenshots/chains.png)

### Rapor arşivi

![Klim Rapor Arşivi](docs/screenshots/reports.png)

### Markdown rapor ve worktree özeti

![Klim Markdown Rapor](docs/screenshots/report-view.png)

</details>

## Temel özellikler

- **Headless CLI ve shell completion (`klim`).** Web arayüzü olmadan iş, zincir, prompt, agent, geçmiş, rapor ve zamanlayıcı yönetimi sağlar (`run`, `status`, `doctor`, `jobs`, `chains`, `prompts`, `agents`, `history`, `reports`, `schedule`, `cron`, `gc`, `ui`, `completion`, `version`, `--json`, `--dry-run`). Kaydedilmiş işleri, zincirleri ve promptları `jobs|chains|prompts update` ile yerinde düzenleyin (okuma-değiştirme-yazma, `--dry-run`, `--json`). `klim completion <shell>` ile `bash`, `zsh`, `fish` ve `pwsh` için dinamik tab tamamlama üretir.
- **Lineer iş zincirleri (`klim chains` ve `klim-handoff`).** Mevcut işleri sıralı olarak bağlar (örneğin Denetim, ardından 2. Görüş ve Aksiyon Planı). Farklı agent'lar arasında yapılandırılmış `klim-handoff` JSON çıktısı aktarır, her koşumu `chains/<id>/runs/<run_id>/step-NN-<job_id>/` altında saklar, `best_effort`/`strict` doğrulama, `continue: false` ile erken durdurma ve zincir bazlı zamanlama destekler.
- **Headless çalıştırıcı ve izole worktree modları.** İş bazlı `flock` kilidi (`skipped_locked`), süreç grubu tabanlı `timeout_sec` sonlandırması (`timeout`) ve shell'siz `Open3` argüman dizisi çalıştırması uygular. Varsayılan mod `read_only` olup opsiyonel `worktree_write` modu değişiklikleri izole `klim/<job>/<ts>` Git worktree dalında yerelde commit eder, rapora `Worktree Summary` ekler ve geçici klasörü temizler (asla push yapmaz); açık rızayla seçilen `worktree_autonomous` modu ise agent'a izole `klim/...` dalını push etmesini ve `gh`/`glab` ile PR yönetmesini prompt düzeyinde (Git zorlaması olmadan) talimat olarak verir.
- **Yerel dashboard (`klim ui`).** Sinatra + Puma tabanlı `127.0.0.1:4567` arayüzü sunar. İş/Zincir/Prompt/Betik formlarında yerel agent ile AI Taslak otomatik doldurma, İş Zincirleri (`/chains`), Rapor Arşivi (`/reports`) ve takip işi/zinciri bağlantıları, Sistem Tanılama (`/system`), Prompt ve Betik kütüphaneleri, filtrelenebilir/sayfalı geçmiş, güvenli HTML/`?view=raw`/`stderr` rapor görüntüleyici, zamanlayıcı yönetimi (`/cron`) ve log görüntüleyici içerir.
- **Çoklu platform zamanlayıcı (`klim schedule` / `klim cron`).** Yalnızca kullanıcı seviyesinde çalışır: Linux'ta user `crontab`, macOS'ta `~/Library/LaunchAgents` (`launchd`), Windows'ta `schtasks.exe` (Task Scheduler).

## Kabuk tamamlama (Shell completion)

```bash
# Bash
eval "$(klim completion bash)"
# Zsh
eval "$(klim completion zsh)"
# Fish
klim completion fish | source
# PowerShell (pwsh)
klim completion pwsh | Out-String | Invoke-Expression
```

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

- `klim` (`skills/klim/SKILL.md`): Uçtan uca headless CLI kullanımı (`doctor`, `jobs`/`chains`/`prompts` oluşturma ve yerinde `update`, `chains`, `klim-handoff`, `worktree_write`, `run`, `reports`, `history`, `gc`, `--json`, `--dry-run`).
- `klim-scheduling` (`skills/klim-scheduling/SKILL.md`): İşler ve zincirler için kullanıcı seviyesinde çapraz platform zamanlama (`crontab`, `launchd`, `schtasks`) ve sorun giderme.

## Dokümantasyon

Dokümantasyon Diátaxis yapısını izler (kanonik İngilizce ve `*.tr.md` Türkçe çeviriler):

| Tür | Türkçe | English | Amaç |
|---|---|---|---|
| Hızlı başlangıç (Tutorial) | [docs/getting-started.tr.md](docs/getting-started.tr.md) | [docs/getting-started.md](docs/getting-started.md) | Kurulumdan ilk işe ve rapora adım adım rehber |
| Kullanım senaryoları (How-to) | [docs/use-cases.tr.md](docs/use-cases.tr.md) | [docs/use-cases.md](docs/use-cases.md) | Gece denetimleri, çoklu agent zincirleri, izole worktree düzeltmeleri ve Web UI taslak akışları |
| Zincir desenleri (How-to) | [docs/chain-patterns.tr.md](docs/chain-patterns.tr.md) | [docs/chain-patterns.md](docs/chain-patterns.md) | İş başına dalga, depo geneli tarama, doğrulama döngüsü ve prompt yerleşimi için düz metin tarifler |
| Mimari (Explanation) | [docs/architecture.tr.md](docs/architecture.tr.md) | [docs/architecture.md](docs/architecture.md) | Bileşenler, çalıştırma modları (`prompt`/`inline`/`file`), `flock`/timeout ve güvenlik |
| Kontratlar (Reference) | [docs/api-and-data-contracts.tr.md](docs/api-and-data-contracts.tr.md) | [docs/api-and-data-contracts.md](docs/api-and-data-contracts.md) | CLI komutları, çıkış kodları, HTTP uç noktaları ve JSON/JSONL şemaları |
| Yapılandırma (Reference) | [docs/config-reference.tr.md](docs/config-reference.tr.md) | [docs/config-reference.md](docs/config-reference.md) | Ortam değişkenleri, betik değişkenleri ve kullanıcı veri dizini düzeni |
| Runbook (How-to) | [docs/runbook.tr.md](docs/runbook.tr.md) | [docs/runbook.md](docs/runbook.md) | Tanılama, kullanıcı zamanlayıcı yönetimi ve sorun giderme |

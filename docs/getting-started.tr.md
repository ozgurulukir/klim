# Hızlı Başlangıç

[English](getting-started.md) | Türkçe

Bu rehber, Klim kurulumundan ilk headless işi çalıştırmaya, raporları incelemeye ve kullanıcı seviyesinde zamanlamayı etkinleştirmeye kadar adım adım ilerler.

## 1. Kurulum

```bash
gem install klim
klim doctor
```

Kaynak koddan:

```bash
bundle install
bundle exec ruby test/audit_manager_test.rb
bundle exec exe/klim doctor
```

## 2. Kurulu Headless Agent'ları Kontrol Et

```bash
klim agents
```

Desteklenen sağlayıcılar: `agy`, `claude`, `codex`, `opencode`, `gemini` ve `custom`.

## 3. İlk İşi Oluştur ve Çalıştır (Headless)

`--prompt-id repo-audit`, ilk çalıştırmada otomatik oluşturulan 4 hazır prompttan birini kullanır (`repo-audit`, `weekly-changes`, `security-check`, `docs-sync`). Hazır promptları görmek için `klim prompts list` çalıştırabilir veya kendi talimatınızı doğrudan `--prompt "..."` ile verebilirsiniz.

```bash
klim jobs create \
  --id my-repo-audit \
  --name "My Repo Nightly Audit" \
  --repo /path/to/your/repo \
  --agent claude \
  --prompt-id repo-audit

# Güvenli dry-run (harici AI CLI çağrılmaz)
klim run my-repo-audit --dry-run

# Gerçek çalıştırma
klim run my-repo-audit

# Son Markdown raporunu oku
klim reports my-repo-audit
```

## 4. Kullanıcı Seviyesi Zamanlamayı Etkinleştir

```bash
# OS'ye özgü zamanlama önizlemesi (Linux: crontab, macOS: launchd, Windows: schtasks)
klim schedule preview

# Kullanıcı zamanlayıcısına kur
klim schedule install

# Etkin kullanıcı zamanlamalarını incele
klim schedule status
```

## 5. İsteğe Bağlı Yerel Web UI

```bash
klim ui
```

`http://127.0.0.1:4567` adresini açın. Dili değiştirmek için üst çubuktaki `EN / TR` seçicisini kullanın veya `KLIM_LANG=tr` ayarlayın.

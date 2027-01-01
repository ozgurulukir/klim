---
title: Hızlı Başlangıç
description: Kurulumdan ilk headless işe, rapora ve kullanıcı seviyesi zamanlamaya adım adım rehber.
category: Başlangıç
order: 1
lang: tr
kind: doc
source_doc: docs/getting-started.tr.md
---
# Hızlı Başlangıç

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

Klim yerleşik prompt veya örnek iş dağıtmaz. Talimatınızı doğrudan `--prompt "..."` ile verebilir ya da önce `klim prompts create` ile yeniden kullanılabilir prompt oluşturup `--prompt-id <id>` ile bağlayabilirsiniz.

```bash
klim jobs create \
  --id my-repo-audit \
  --name "My Repo Nightly Audit" \
  --repo /path/to/your/repo \
  --agent claude \
  --prompt "Bu depoda salt-okunur bir denetim yap ve temel bulguları Markdown olarak özetle."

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

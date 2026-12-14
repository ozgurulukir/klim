# Hızlı başlangıç

[English](getting-started.md) | Türkçe

Bu rehber, Klim'i yerel makinede kurar, dashboard'u başlatır, işleri tanımlar ve ilk raporu görüntüler. Tüm işlemler kullanıcı seviyesinde gerçekleşir; root veya sistem dizinlerine (`/etc`, `/var/log`, `/usr/local/bin`) dokunulmaz.

Bu rehber bir eğitim (tutorial) belgesidir. Tüm HTTP uç noktaları ve veri şemaları için [API ve veri kontratları](api-and-data-contracts.md), günlük işletim ve crontab yönetimi için [İşletim runbook'u](runbook.md) belgesine bakın.

## Ön koşullar

Kuruluma başlamadan önce aşağıdaki araçların kurulu olduğunu doğrulayın:

```bash
ruby --version
bundle --version
bundle exec exe/klim agents
git --version
```

`Gemfile` içindeki bağımlılıklar Ruby 3.4 ve Bundler 4.1 ortamında doğrulanmıştır. Seçtiğiniz headless agent komutu `PATH` içinde değilse iş formundaki `agent_bin` alanında tam yolunu verebilirsiniz.

## 1. Bağımlılıkları kurun

Proje dizininde Bundler ile gem bağımlılıklarını yükleyin:

```bash
cd /path/to/kilim
bundle install
```

Test paketini çalıştırarak temel ortamın hazır olduğunu doğrulayın:

```bash
bundle exec ruby test/audit_manager_test.rb
```

Beklenen sonuç: `6 runs, 55 assertions, 0 failures, 0 errors, 0 skips`.

## 2. Dashboard'u başlatın

Web arayüzünü yerel loopback (`127.0.0.1:4567`) üzerinde başlatın:

```bash
bundle exec ruby bin/ui.rb
```

İlk çalıştırmada uygulama `data/` dizin yapısını (`jobs.json`, `scripts/`, `reports/`, `locks/`, `logs/`) ve salt-okunur örnek bir iş (`sample-local-audit`) ile `data/scripts/sample-local-audit.sh` betiğini otomatik oluşturur.

Başka bir terminalde sağlık kontrolü yapın:

```bash
curl -sf http://127.0.0.1:4567/health
```

Beklenen çıktı:

```json
{"status":"ok","jobs_count":1}
```

## 3. İlk `inline` denetim işini oluşturun

Tarayıcıda `http://127.0.0.1:4567/jobs/new` sayfasını açın veya aşağıdaki formu doldurarak bir iş oluşturun:

1. **Is ID:** `kilim-inline`
2. **Is Adi:** `Kilim Inline Denetim`
3. **Hedef Yerel Depo Dizini (`repo_dir`):** `/path/to/kilim`
4. **Script Kaynak Tipi (`source_type`):** `Formdan Girilen Script (inline -> data/scripts/<job_id>.sh)`
5. **Inline Denetim Scripti:** Varsayılan şablonu koruyun veya kendi salt-okunur Bash betiğinizi girin.
6. **Isi Olustur** düğmesine tıklayın.

Aynı işi komut satırından oluşturmak için:

```bash
curl -sf -o /dev/null -w "HTTP %{http_code}\n" -X POST http://127.0.0.1:4567/jobs \
  --data-urlencode "id=kilim-inline" \
  --data-urlencode "name=Kilim Inline Denetim" \
  --data-urlencode "enabled=true" \
  --data-urlencode "repo_dir=$PWD" \
  --data-urlencode "agent_type=agy" \
  --data-urlencode "agent_bin=agy" \
  --data-urlencode "audit_prompt=Bu yerel depoda salt-okunur denetim yap." \
  --data-urlencode "source_type=inline" \
  --data-urlencode 'inline_script=#!/usr/bin/env bash
set -euo pipefail
echo "# Kilim Inline Raporu"
echo "| Kriter | Durum |"
echo "|---|---|"
echo "| Calisma Agaci | Kontrol Edildi |"' \
  --data-urlencode "timeout_sec=120" \
  --data-urlencode "cron_expr=15 2 * * *"
```

Oluşturulan betiğin `data/scripts/` altında çalıştırılabilir olarak saklandığını doğrulayın:

```bash
ls -la data/scripts/kilim-inline.sh
```

## 4. İlk `file` denetim işini oluşturun

Mevcut bir betik dosyasını (`examples/sample_file_audit.sh`) kullanan ikinci bir iş ekleyin:

```bash
curl -sf -o /dev/null -w "HTTP %{http_code}\n" -X POST http://127.0.0.1:4567/jobs \
  --data-urlencode "id=kilim-file" \
  --data-urlencode "name=Kilim File Denetim" \
  --data-urlencode "enabled=true" \
  --data-urlencode "repo_dir=$PWD" \
  --data-urlencode "agent_type=agy" \
  --data-urlencode "agent_bin=agy" \
  --data-urlencode "audit_prompt=Bu yerel depoda salt-okunur dosya script denetimi yap." \
  --data-urlencode "source_type=file" \
  --data-urlencode "script_path=$PWD/examples/sample_file_audit.sh" \
  --data-urlencode "timeout_sec=180" \
  --data-urlencode "cron_expr=30 2 * * *"
```

`sample_file_audit.sh` betiği ve `prompt` modu `AUDIT_DRY_RUN=1` verildiğinde harici agent çağrısı yapmadan hızlı bir özet Markdown raporu üretir.

## 5. İşleri çalıştırın ve raporu görüntüleyin

`examples/sample_file_audit.sh` betiğini dry-run modunda headless runner ile çalıştırın:

```bash
AUDIT_DRY_RUN=1 bundle exec ruby bin/runner.rb kilim-file
```

Üretilen JSONL kaydını ve güncel rapor bağlantısını doğrulayın:

```bash
tail -n 1 data/history.jsonl
ls -la data/reports/latest-kilim-file.md
```

Dashboard'da (`http://127.0.0.1:4567`) **Son Denetim Kosumlari** tablosundaki `HTML` bağlantısıyla biçimli raporu, `Ham` bağlantısıyla ham Markdown metnini açın.

## Sonraki adımlar

- Zamanlanmış otomatik koşum eklemek için [İşletim runbook'u](runbook.md) belgesindeki kullanıcı crontab bölümünü izleyin.
- Ortam değişkenlerini özelleştirmek için [Yapılandırma referansı](config-reference.md) belgesine bakın.
- Sistemin kilit, timeout ve güvenlik sınırlarını anlamak için [Mimari ve tasarım açıklaması](architecture.md) belgesini okuyun.

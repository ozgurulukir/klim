# İşletim ve sorun giderme runbook'u

[English](runbook.md) | Türkçe

Bu belge, Klim'in kurulum, günlük işletim, kullanıcı zamanlayıcı yönetimi ve sorun giderme adımlarını sıralı olarak verir. Mimari arka plan için [Mimari ve tasarım açıklaması](architecture.tr.md), tüm şemalar için [API ve veri kontratları](api-and-data-contracts.tr.md) belgesine bakın. Bu runbook uzak sunucu dağıtımı, ters vekil (reverse proxy) veya root/sistem crontab yapılandırmasını kapsamaz.

## Risk göstergesi

- `[SAFE]` : İstediğiniz zaman çalıştırılabilir; kalıcı sistem veya kullanıcı zamanlamasını değiştirmez.
- `[USER-STATE]` : Proje altındaki `data/` dizinini veya mevcut kullanıcının `crontab` kaydını günceller.
- `[MANUAL]` : Terminal dışında (tarayıcı veya editör) yapılan işlem.

## TL;DR mutlu yol

```bash
# [SAFE] Bağımlılıklar ve testler
cd /path/to/kilim && bundle install && bundle exec ruby test/audit_manager_test.rb

# [USER-STATE] Dashboard'u başlat (ilk çalışmada data/ yapısını oluşturur)
bundle exec ruby bin/ui.rb

# [SAFE] Crontab bloğunu önizle
./bin/setup_cron.sh --preview

# [USER-STATE] Crontab bloğunu mevcut kullanıcıya uygula
./bin/setup_cron.sh --install
```

## Ön koşullar

Komutları çalıştırmadan önce araç sürümlerini doğrulayın:

```bash
# [SAFE]
ruby --version
bundle --version
bundle exec exe/klim agents
git --version
crontab -l >/dev/null 2>&1; echo "crontab exit=$?"
```

Not: `crontab -l` kullanıcının henüz crontab'ı yoksa `1` dönebilir; bu normaldir.

## Prosedür 1: Dashboard ve headless çalıştırıcı

1. `[SAFE]` Proje dizininde bağımlılıkların yüklü olduğunu testlerle doğrulayın:

```bash
cd /path/to/kilim
bundle exec ruby test/audit_manager_test.rb
```

2. `[USER-STATE]` Dashboard sunucusunu başlatın:

```bash
# Varsayılan: http://127.0.0.1:4567
bundle exec ruby bin/ui.rb

# Farklı port kullanmak için
AUDIT_UI_PORT=4568 bundle exec ruby bin/ui.rb
```

3. `[SAFE]` Başka bir terminalde sağlık kontrolü yapın:

```bash
curl -sf http://127.0.0.1:4567/health
```

4. `[USER-STATE]` Headless runner ile tek bir işi veya tüm aktif işleri çalıştırın:

```bash
# Tüm aktif (enabled: true) işleri çalıştır
bundle exec ruby bin/runner.rb

# Tek bir işi çalıştır
bundle exec ruby bin/runner.rb sample-local-audit
```

**Geri alma (rollback):** `bin/ui.rb` sürecini `Ctrl+C` ile durdurun. Üretilen raporlar ve `history.jsonl` kayıtları salt-eklenir (append-only); istenirse `data/reports/` ve `data/history.jsonl` yedeklenip temizlenebilir.

## Prosedür 2: Kullanıcı crontab'ına ekleme ve kaldırma

`klim schedule` (ve `bin/setup_cron.sh`) yalnızca mevcut kullanıcının zamanlayıcısına dokunur; Linux crontab'da `# BEGIN KLIM MANAGED BLOCK` ve `# END KLIM MANAGED BLOCK` işaretçileri arasındaki bloğu yönetir.

1. `[SAFE]` Eklenecek blok satırlarını önizleyin:

```bash
cd /path/to/kilim
./bin/setup_cron.sh --preview
```

`HOME`, `PATH`, `RUBY_BIN` ve `BUNDLE_BIN` değerlerinin doğru ortamı gösterdiğini kontrol edin.

2. `[USER-STATE]` Onaylı kurulumu çalıştırın (önerilen):

```bash
# Etkileşimli onay ister
./bin/setup_cron.sh --install

# Otomasyon için onaysız uygular
./bin/setup_cron.sh --install --yes
```

`data/jobs.json` güncellenip yeni bir aktif iş eklendiğinde aynı komutu tekrar çalıştırmak güvenlidir (idempotent); mevcut blok yenisiyle değiştirilir.

3. `[USER-STATE]` **Geri alma (rollback):** Yalnızca bu projeye ait bloğu kullanıcı crontab'ından kaldırın:

```bash
./bin/setup_cron.sh --remove
```

## Çalıştığını doğrulama

```bash
# [SAFE] Dashboard ayakta mı?
curl -sf http://127.0.0.1:4567/health

# [SAFE] Son koşum kaydı ve latest symlink mevcut mu?
tail -n 3 data/history.jsonl
ls -la data/reports/latest-*.md

# [SAFE] Crontab bloğu kurulu mu?
crontab -l | sed -n '/BEGIN KLIM MANAGED BLOCK/,/END KLIM MANAGED BLOCK/p'
```

## Sorun giderme

### Koşum `skipped_locked` durumunda kalıyor
**Symptom:** `data/history.jsonl` kaydında `"status":"skipped_locked"` ve `"report_file":null` görünüyor.
**Cause:** Aynı `job_id` için `data/locks/<job_id>.lock` dosyası başka bir süreç tarafından tutuluyor.
**Fix:** Önce aktif bir `runner.rb` süreci olup olmadığını kontrol edin. Süreç yoksa kilit dosyası otomatik serbest kalmış olmalıdır; yeniden çalıştırın:

```bash
# [SAFE]
ps -ef | grep bin/runner.rb | grep -v grep || true
bundle exec ruby bin/runner.rb <job_id>
```

### Koşum `timeout` ile sonlanıyor
**Symptom:** `data/history.jsonl` kaydında `"status":"timeout"` ve `"exit_code":null` görünüyor.
**Cause:** Betik veya headless agent CLI çağrısı iş tanımındaki `timeout_sec` süresini aştı; runner süreç grubuna `TERM` / `KILL` gönderdi.
**Fix:** `[MANUAL]` Dashboard'da (`/jobs/<job_id>/edit`) ilgili işin `timeout_sec` değerini artırın veya betiğin topladığı bağlam çıktısını daraltın. Ayrıntı için ilgili `.err.log` dosyasını inceleyin.

### Rapor görüntüleyici `403` dönüyor
**Symptom:** `/reports?file=...` isteğinde `Erisim reddedildi veya rapor bulunamadi.` metni ve HTTP `403` dönüyor.
**Cause:** İstenen dosya mevcut değil, uzantısı `.md` veya `.err.log` değil ya da yapılandırılmış `report_dir` köklerinin dışında kalıyor.
**Fix:** Dashboard'daki rapor bağlantısını kullanın veya dosyanın `data/reports/` (ya da işin `report_dir` alanı) altında olduğunu doğrulayın:

```bash
# [SAFE]
ls -la data/reports/
```

### `bin/setup_cron.sh` `ruby veya bundle PATH icinde bulunamadi` hatası veriyor
**Symptom:** `Hata: ruby veya bundle PATH icinde bulunamadi.`
**Cause:** `rbenv` veya benzeri sürüm yöneticisi shim dizini mevcut kabuğun `PATH` değişkeninde yok.
**Fix:** Shim dizinini `PATH` içine ekleyip tekrar çalıştırın:

```bash
# [SAFE]
export PATH="$HOME/.rbenv/shims:$HOME/.local/bin:$PATH"
./bin/setup_cron.sh --preview
```

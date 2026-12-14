# Runbook

[English](runbook.md) | Türkçe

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
- **Windows:** Windows Görev Zamanlayıcısı (`schtasks.exe` ile `\Klim\<job_id>`)

```bash
klim schedule preview
klim schedule install
klim schedule status
klim schedule remove
```

## Sorun Giderme

- **İş `skipped_locked` ile çıkıyor:** Aynı `job_id` için başka bir koşum `<data_dir>/locks/<job_id>.lock` kilidini tutuyor. Bitmesini bekleyin veya çalışan süreçleri kontrol edin.
- **İş `timeout` ile çıkıyor:** `--timeout` değerini artırın (varsayılan `300` saniye) veya prompt kapsamını daraltın.
- **Agent binary bulunamadı (`exit_code: 127`):** `PATH` çözümlemesini görmek için `klim agents` çalıştırın veya işte `--bin /tam/yol/agent` belirtin.
- **stderr çıktısını inceleme:** `<data_dir>/reports/audit-<id>-<timestamp>.err.log` dosyasını kontrol edin veya `klim ui` içinde `stderr` bağlantısını açın.

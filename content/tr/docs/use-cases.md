---
title: Kullanım Senaryoları
description: Gece denetimleri, çoklu agent zincirleri, izole worktree düzeltmeleri ve Web UI taslak akışları.
category: Rehberler
order: 2
lang: tr
kind: doc
source_doc: docs/use-cases.tr.md
---
# Kullanım senaryoları

Bu rehber Klim ile en sık kullanılan beş pratik iş akışını gösterir: periyodik salt-okunur denetimler, çoklu agent ile 2. görüş zincirleri, izole worktree kod düzeltmeleri, karma inceleme-düzeltme-doğrulama zincirleri ve yerel Web arayüzünde AI Taslak akışı.

## 1. Birden fazla repoda gece salt-okunur denetimler

Depolarınızda hiçbir dosya değişikliği yapmadan düzenli rapor almak için varsayılan `read_only` modunu kullanın.

1. Önce `klim prompts create` ile kendi yeniden kullanılabilir promptlarınızı oluşturun (veya doğrudan `--prompt "..."` verin), ardından her repo için bir iş tanımlayın:

```bash
klim prompts create \
  --id security-check \
  --title "Güvenlik & Bağımlılık" \
  --content "Bu depoda salt-okunur güvenlik ve bağımlılık incelemesi yapıp öncelikli bulguları Markdown olarak raporla."

klim prompts create \
  --id docs-sync \
  --title "Doküman Kontrolü" \
  --content "README ve docs/ belgelerini kaynak kodla salt-okunur karşılaştırıp sapmaları raporla."

klim jobs create \
  --id api-security-audit \
  --name "API Güvenlik Denetimi" \
  --repo /path/to/api-service \
  --agent claude \
  --prompt-id security-check \
  --cron "0 2 * * *"

klim jobs create \
  --id web-docs-sync \
  --name "Web Doküman Kontrolü" \
  --repo /path/to/web-app \
  --agent agy \
  --prompt-id docs-sync \
  --cron "30 2 * * 1"
```

2. Dry-run ile doğrulayın ve kullanıcı seviyesi zamanlayıcıya kaydedin:

```bash
klim run api-security-audit --dry-run
klim schedule preview
klim schedule install
```

3. Son raporu terminalden okuyun veya `klim ui` arayüzünü açın:

```bash
klim reports api-security-audit
```

## 2. Çoklu agent ile 2. görüş zinciri

Bir agent'ın depoyu inceleyip ikinci bir agent'ın bulguları doğrulaması, yanlış alarmları elemesi veya aksiyon planı çıkarması için lineer zincir kullanın.

1. Aynı repo için farklı agent'larla iki salt-okunur iş tanımlayın:

```bash
klim jobs create \
  --id repo-audit-step \
  --name "Birincil Repo Denetimi" \
  --repo /path/to/project \
  --agent agy \
  --prompt "Bu depoda salt-okunur denetim yap ve klim-handoff JSON özeti üret."

klim jobs create \
  --id second-opinion-step \
  --name "İkinci Görüş İncelemesi" \
  --repo /path/to/project \
  --agent opencode \
  --args "--pure" \
  --prompt "Önceki adımın bulgularını kod tabanıyla karşılaştırarak doğrula, yanlış alarmları ele ve gerçek sorunları önceliklendir."
```

2. İşleri bir zincirde birleştirin. Yapılandırılmış `klim-handoff` JSON bloğu eksikse önceki rapora düşmek için `--handoff best_effort` (varsayılan), geçerli JSON zorunlu kılmak için `--handoff strict` kullanın:

```bash
klim chains create \
  --id audit-second-opinion \
  --name "Denetim ve 2. Görüş" \
  --steps repo-audit-step,second-opinion-step \
  --handoff best_effort \
  --cron "0 3 * * 1"
```

3. Önce dry-run yapın, ardından zinciri çalıştırıp adım çıktılarını inceleyin:

```bash
klim chains run audit-second-opinion --dry-run
klim chains run audit-second-opinion
klim chains runs audit-second-opinion
```

Birinci adım `klim-handoff` JSON bloğunda `"continue": false` dönerse (örneğin bulgu yoksa), Klim kalan adımları `skipped_by_handoff` olarak işaretler ve zinciri erken sonlandırır.

## 3. Aktif dalınıza dokunmadan izole otomatik düzeltmeler

Bir coding agent'ın aktif çalışma ağacınızı bozmadan ve uzak depoya push yapmadan düzeltme uygulayıp yerelde commit etmesini istediğinizde `--workspace worktree_write` kullanın.

1. Git depo kökünü hedefleyen bir `worktree_write` işi oluşturun. İzole dalı `HEAD` yerine belirli bir ref'ten kesmek için `--base-ref <revspec>` (örneğin `origin/main`, bir tag veya commit) ekleyin; Klim asla fetch yapmaz, dolayısıyla remote-tracking ref'ler yalnızca son `git fetch` kadar tazedir:

```bash
klim jobs create \
  --id lint-and-fix \
  --name "Otomatik Lint ve Hata Düzeltme" \
  --repo /path/to/project \
  --agent claude \
  --workspace worktree_write \
  --base-ref origin/main \
  --prompt "Depodaki lint hatalarını ve küçük bugları bul, güvenli düzeltmeleri uygula, testleri çalıştır ve değişiklikleri özetle. Push yapma."
```

2. İşi çalıştırın:

```bash
klim run lint-and-fix
```

3. Koşum sonrası sonucu inceleyin:
   - Aktif dalınız ve çalışma dizininiz değişmez.
   - Agent dosya değiştirdiyse Klim bunları yerelde `klim/lint-and-fix/<timestamp>` dalına commit eder, geçici worktree klasörünü siler ve Markdown raporunun sonuna `Worktree Summary` (`git diff --stat` ve dal adı) ekler.
   - Dosya değişikliği yoksa Klim boş dalı otomatik olarak siler.

4. Üretilen dalı deponuzda inceleyin, birleştirin veya silin:

```bash
git diff main..klim/lint-and-fix/<timestamp>
git merge klim/lint-and-fix/<timestamp>
# Veya vazgeçmek için:
git branch -D klim/lint-and-fix/<timestamp>
```

## 4. Aynı repoda inceleme, düzeltme ve doğrulama zinciri

Aynı zincirde `read_only` ve `worktree_write` işlerini bir arada kullanabilirsiniz. Klim zincir boyunca her repo için en son üretilen `worktree_branch` bilgisini korur; araya `read_only` bir adım girse bile aynı repodaki sonraki adımlar önceki commit'leri görebilir veya onların üzerine devam edebilir.

1. Aynı repo için üç iş tanımlayın:
   - `step-review` (`read_only`): somut hataları bulur ve `klim-handoff` özeti üretir.
   - `step-fix` (`worktree_write`): düzeltmeleri izole `klim/step-fix/<ts>` dalında uygular ve yerelde commit eder.
   - `step-verify` (`read_only`): handoff bağlamındaki `KLIM_PREV_WORKTREE_BRANCH` değişkenini okur, `git diff main..$KLIM_PREV_WORKTREE_BRANCH` çıktısını inceler ve yamanın merge edilmeye uygun olup olmadığını raporlar.

2. Üç işi zincire bağlayın:

```bash
klim chains create \
  --id review-fix-verify \
  --name "İnceleme, Düzeltme ve Doğrulama" \
  --steps step-review,step-fix,step-verify \
  --handoff best_effort
```

3. Zinciri çalıştırın:

```bash
klim chains run review-fix-verify
```

Aynı repo için dördüncü bir `worktree_write` adımı eklerseniz Klim yeni worktree'yi `HEAD` yerine `step-fix` adımının oluşturduğu dal üzerinden açar ve önceki commit'leri korur.

### Otonom PR yaşam döngüsü (`worktree_autonomous`)

Açık rızayla uçtan uca bir PR akışı (`issue çöz -> PR aç -> review -> bulguları düzelt -> PR güncelle -> PR merge`) kurmak istediğinizde push veya PR yöneten adımlarda `--workspace worktree_autonomous` kullanın:

- Agent'lar dosya düzenleyebilir, commit atabilir, yalnızca izole `klim/...` dalına push yapabilir ve `gh`/`glab` ile PR açıp güncelleyip merge edebilir; prompt onlara `--force` push ve `main`/`master`'a doğrudan push yapmamalarını talimat olarak verir (Klim bunu Git düzeyinde zorunlu kılmaz).
- Aynı repodaki bir zincirde sonraki `worktree_autonomous` adımları, önceki adımın açtığı **aynı `klim/...` dalını doğrudan devralır**; böylece düzeltme commit'leri aynı açık PR dalına pushlanır.
- Otonom merge için GitHub Branch Protection + zorunlu CI kontrollerini açık tutun ve merge adımından önce `read_only` bir doğrulama kapısı (`klim-handoff` içinde `"continue": false`) veya `gh pr merge --auto --squash` kullanın.

## 5. Web arayüzünde AI Taslak ve rapordan takip akışı

Görsel bir akış tercih ediyorsanız yerel dashboard'u başlatın:

```bash
klim ui
```

Tarayıcıda `http://127.0.0.1:4567` adresini açın:

1. **Yerel agent ile form taslağı oluşturma.** `/jobs/new`, `/chains/new`, `/prompts/new` ve `/scripts/new` sayfalarındaki AI Taslak kartına ne yapmak istediğinizi düz metinle yazıp **Formu Doldur** düğmesine tıklayın. Klim seçili agent'ı boş bir geçici dizinde salt-okunur çalıştırır ve kaydetmeden önce inceleyebilmeniz için form alanlarını doldurur. `/chains/new` ekranında eksik işler varsa tek tıkla oluşturulabilecek önerilen iş listesi sunulur.
2. **Herhangi bir rapordan takip işi veya zinciri başlatma.** `/reports` sayfasından bir Markdown raporu açıp **Takip İşi** veya **Takip Zinciri** bağlantısına tıklayın. Klim rapor dosya adını AI Taslak alanına önceden yerleştirerek hızlıca doğrulama veya düzeltme akışı kurmanızı sağlar.

## İlgili dokümantasyon

- Kurulum ve ilk iş için [Hızlı başlangıç](/tr/docs/getting-started/)
- İş başına dalga, depo geneli tarama, doğrulama döngüsü ve `AGENTS.md` ile zincir prompt'u ayrımı için [Zincir desenleri](/tr/docs/chain-patterns/)
- CLI çıkış kodları, JSON şemaları ve `klim-handoff` alanları için [API ve veri kontratları](/tr/docs/cli-and-api/)
- Zamanlayıcı yönetimi ve sorun giderme için [Runbook](/tr/docs/runbook/)

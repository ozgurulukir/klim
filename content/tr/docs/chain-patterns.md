---
title: Zincir Desenleri
description: Issue başına dalgalar, depo geneli taramalar ve doğrulama döngüleri için klim-handoff zarfıyla lineer zincir desenleri.
category: Rehberler
order: 4
lang: tr
kind: doc
source_doc: docs/chain-patterns.tr.md
---
# Zincir desenleri

Klim zincirleri mevcut işleri lineer olarak çalıştırır ve adımlar arasında bağlamı `klim-handoff` zarfıyla aktarır (alan tanımları için bkz. [API ve veri kontratları](/tr/docs/cli-and-api/#yapılandırılmış-handoff-zarfı-klim-handoff)). Zincirler dallanan bir iş akışı motoru değildir; bağımsız dalgalar arasındaki sıralama, Klim dışındaki bir çalıştırıcı (betik, cron işi veya zamanlayıcı) ile yönetilir.

Bu desenler içerik ve adım listeleridir, içe aktarılabilir JSON varlıkları değildir. Klim ne prompt kütüphanesi ne de örnek zincir/iş JSON'u gönderir; kendi işlerinizi ve prompt'larınızı yazın, paylaşılan dokümantasyonda yalnızca `<data_dir>`, `<org>/<repo>`, `<base>`, `<chain_id>` gibi yer tutucular kullanın. Bkz. [CONTRIBUTING.md](https://github.com/ozgurulukir/klim/blob/master/CONTRIBUTING.md) ve [klim skill](https://github.com/ozgurulukir/klim/blob/master/skills/klim/SKILL.md#chain-recipes).

## İş başına dalga

Her iş için bir zincir; dalgaların ön koşullara göre sıralanması harici bir çalıştırıcı ile yapılır.

```text
implement -> salt-okunur review -> fix -> merge
```

### Adım sırası

1. **Uygulama:** izole `worktree_autonomous` adımı işi çözer, deponun kapılarını çalıştırır, `klim/...` dalını push eder ve taslak PR açar. Handoff, iş kimliğini, PR numarasını, dalı ve kontrol durumunu `data` içinde taşır.
2. **Salt-okunur inceleme:** `read_only` adımı PR farkını inceler, somut bulguları `data` içinde, insan özetini `summary` içinde bildirir.
3. **Düzeltme:** `worktree_autonomous` adımı aynı `klim/...` dalında devam eder, düzeltmeleri push eder ve kontrol durumunu yeniden okur.
4. **Birleştirme:** zorunlu kontrol durumunu kendisi okuyan ve yalnızca yeşilse birleştiren adım.

### Sıralama ve durdurma koşulları

Harici çalıştırıcı, bir dalgayı başlatmadan önce bağımlı işlerin/PR'ların kapandığını kontrol eder; ön koşul açıksa kısmi iş yapmak yerine kısa bir `blocker` ile handoff durdurması üretir. Zincir içinde zorunlu bir kontrol kırmızıysa veya `data`/`blocker` içinde gerçek bir engel varsa `continue: false` ve kısa `blocker` ile durun; normal ve iş yapmayan adımlar her zaman `continue: true` üretir (bkz. [zincir yazma kontrol listesi](https://github.com/ozgurulukir/klim/blob/master/skills/klim/SKILL.md#chain-authoring-checklist)).

## Depo geneli tarama

İş başına zincir yerine tüm kuyruk üzerinde tek zincir.

```text
işleri çöz -> açık PR'ları incele -> bağımlılık sırasıyla birleştir ve base'i senkronize et
```

### Adım sırası

1. **İşleri çöz:** her iş için bir PR üretin; dosyalar çakışıyorsa PR'ları üst üste (stacked) yığın ki her PR incelenebilir kalsın.
2. **Açık PR'ları incele:** her PR'ı `read_only` modunda doğrulayın, durum ve engelleri `data` içine kaydedin.
3. **Bağımlılık sırasıyla birleştir ve base'i senkronize et:** bağımlı bir PR'ı ön koşulundan önce asla birleştirmeyin. Ön koşul birleştirildikten sonra bağımlıyı taze base'e yeniden hedefleyip rebase edin, kontrolleri yeniden çalıştırın ve ardından birleştirin.

### Base tazeliği

Klim worktree'leri yerel ref'lerden keser ve yalnızca `--fetch` / `KLIM_FETCH_BEFORE_RUN=1` ile fetch yapar; bu nedenle deponun gerçek varsayılan dalını (`git fetch origin <base>`) alıp rebase veya fast-forward ile başlayın. Prompt'larda ve `base_ref` alanında gerçek varsayılan dalı adlandırın, yer tutucu kullanmayın.

## Doğrulama döngüsü

Birleştirme adımı önceki handoff'a körü körüne güvenmemelidir: handoff, agent üretimi bir rapordur; CI'ın geçtiğinin veya dalın güncel olduğunun kanıtı değildir.

### Kontrol durumu ve hatalı log okuma

1. Push sonrası PR/dal için forge kontrol durumunu okuyun.
2. Zorunlu bir kontrol bekliyorsa `continue: false` ve kısa `blocker` ile durun; başarısız olduysa hatalı logu okuyun.
3. Sorunu aynı dalda düzeltip push edin ve kontrol durumunu yeniden okuyun.
4. Yalnızca zorunlu kontroller yeşil ve branch protection açıkken birleştirin; `--admin` veya birleştirmeyi zorlamak geçerli zincir davranışı değildir.

### Çalışma alanı modları

Push veya PR yöneten adımlarda `worktree_autonomous`, gerçekten salt okunur adımlarda yalnızca `read_only` kullanın (zincir linter'ı `read_only` adımlardaki yazma komutlarını işaretler).

## Nereye ne yazılır

### Deponun kendi `AGENTS.md` / `CONTRIBUTING.md` dosyası

Kalıcı, depoya özgü bilgiler burada durur: varsayılan dal, test/lint/format komutları, CI kuralları, mimari değişmezler ve inceleme kuralları. Bunlara zincir prompt'larından atıf yapın veya `repos.json` profili üzerinden `{{repo.gates}}`, `{{repo.base_ref}}`, `{{repo.gh_slug}}`, `{{repo.invariants}}`, `{{repo.test_isolation}}` belirteçleriyle yükleyin (bilinmeyen belirteçler olduğu gibi kalır).

### Zincir prompt'u veya `--suffix-file`

Göreve özgü talimatlar burada durur: hangi iş/PR ele alınacak, ön koşul kapısı, CI öz-kontrolü ve çıktı kuralları (`data` içinde makine tarafından okunabilir kimlik/durum, kısa `blocker`, insan için `summary`). Deponun tüm katkı rehberini her adım prompt'una kopyalamayın; kişisel prompt, kişisel yol veya hesaba özgü tanımlayıcı asla commit etmeyin.

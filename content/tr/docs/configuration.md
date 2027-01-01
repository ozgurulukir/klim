---
title: Yapılandırma
description: Ortam değişkenleri, betik değişkenleri, sabit varsayılanlar ve kullanıcı veri dizini düzeni.
category: Referans
order: 6
lang: tr
kind: doc
source_doc: docs/config-reference.tr.md
---
# Yapılandırma referansı

Bu belge, Klim'in okuduğu tüm ortam değişkenlerini, betiklere aktarılan değişkenleri ve kullanıcı veri dizini düzenini listeler.

## Uygulama ortam değişkenleri

Klim standart işletim sistemi ortam değişkenlerini doğrudan okur (`.env` otomatik yüklenmez; böylece başka bir projenin dizininde `klim` çalıştırıldığında o projenin `.env` dosyası sızmaz).

```bash
# Linux / macOS (bash, zsh)
export KLIM_LANG=tr
export KLIM_DATA_DIR="$HOME/.local/share/klim"
```

```powershell
# Windows (PowerShell)
$env:KLIM_LANG = "tr"
$env:KLIM_DATA_DIR = "$env:LOCALAPPDATA\klim"
```

| Değişken | Varsayılan | Kaynak | Kullanım |
|---|---|---|---|
| `KLIM_DATA_DIR` | Linux: `$XDG_DATA_HOME/klim` (`~/.local/share/klim`), macOS: `~/Library/Application Support/klim`, Windows: `%LOCALAPPDATA%\klim` | `lib/audit_manager/platform.rb`, `lib/audit_manager/config.rb` | Tüm çalışma verisinin (`jobs.json`, `prompts.json`, `worktrees/`, `worktree_meta/`, `scripts/` ve `scripts/inline/`, `reports/`, `locks/`, `logs/`, `history.jsonl`) saklandığı kullanıcı veri dizini. |
| `AUDIT_DATA_DIR` | `KLIM_DATA_DIR` ile aynı | `lib/audit_manager/platform.rb`, `lib/audit_manager/cli.rb` | `KLIM_DATA_DIR` için eski ad; yalnızca `KLIM_DATA_DIR` ayarlı değilken veya boşsa kullanılır. |
| `KLIM_LANG` | `en` | `lib/audit_manager/i18n.rb` | Varsayılan dil (CLI mesajları ve UI yedeği; `en` veya `tr`). |
| `KLIM_UI_HOST` (alias: `AUDIT_UI_HOST`) | `127.0.0.1` | `lib/audit_manager/platform.rb` | Dashboard Puma sunucusunun dinleyeceği arayüz adresi. Boş veya yalnızca boşluk içeren değerler ayarlanmamış sayılır: çözümleme `KLIM_UI_HOST` → `AUDIT_UI_HOST` → varsayılan sırasını izler ve boş `--host ""` değeri de ortamdan çözümlenen değere düşer. |
| `KLIM_UI_PORT` (alias: `AUDIT_UI_PORT`) | `4567` | `lib/audit_manager/platform.rb` | Dashboard Puma sunucusunun dinleyeceği port (tam sayı). Boş veya yalnızca boşluk içeren değerler ayarlanmamış sayılır: çözümleme `KLIM_UI_PORT` → `AUDIT_UI_PORT` → varsayılan sırasını izler ve boş `--port ""` değeri de ortamdan çözümlenen değere düşer. |
| `AUDIT_DEFAULT_AGENT_TYPE` | `agy` | `lib/audit_manager/config.rb` | Yeni işlerde varsayılan headless agent sağlayıcısı (`agy`, `claude`, `codex`, `opencode`, `gemini`, `custom`). Desteklenmeyen değerler reddedilir. |
| `AUDIT_DEFAULT_AGENT_BIN` (eski adı: `AUDIT_DEFAULT_AGY_BIN`) | sağlayıcı varsayılanı | `lib/audit_manager/config.rb` | Boş `agent_bin` alanında kullanılan varsayılan agent CLI yolu. **Yalnızca güvenilir girdi:** kasıtlı olarak ayarlanmalı, güvenilmeyen/üretilmiş veriden gelmemelidir. Kabul edilen değerler tek bir çalıştırılabilir ad (`codex`) veya güvenilir bir kök altındaki tek bir mutlak yoldur (`PATH` dizini, Klim veri dizini veya Klim kurulum dizini). Boşluk, gömülü argüman veya bu köklerin dışındaki yollar reddedilir. Kayıtlı olmayan bir ikili kullanıldığında stderr'e uyarı yazılır; geçersiz kılma varsayılan agent türüne uygulanır, diğer sağlayıcılar kayıttaki ikilisini kullanır. Birincil değişken ayarlı değilse ya da boşsa eski ad kullanılır. |
| `AUDIT_DRY_RUN` | `0` | `lib/audit_manager/runner.rb`, `examples/sample_file_audit.sh` | `1` olduğunda harici agent CLI çağırmadan etkisiz bir özet raporu üretir. Prompt işlerinde (`worktree_write`/`worktree_autonomous` dahil) garantiler: harici agent çağrılmaz, worktree oluşturulmaz ve depo incelemesi yapılmaz; rapor iş yapılandırmasının önizlemesidir ve depo durumu/commit'in okunmadığını açıkça belirtir. Gerçek depo tanımlayıcıları veya git alt süreç çıktısı yer almaz. `inline`/`file` özel betikleri dry-run sırasında çalıştırılmaz ve prompt işleriyle aynı sentetik raporu/handoff'u alır; yan etkili betikler asla tetiklenmez. Dry-run sırasında bunları çalıştırmak için runner'da bir opt-in seçeneği yoktur. |
| `KLIM_NO_UPDATE_CHECK` | tanımlı değil | `lib/audit_manager/update_checker.rb` | `1` (`true`/`yes`/`on`) olduğunda RubyGems güncelleme kontrollerini ve CLI/UI bildirimlerini devre dışı bırakır. |
| `KLIM_INLINE_REPORT_MAX_BYTES` | `16384` | `lib/audit_manager/config.rb` | Agent prompt'una eklenen `context_report_path` rapor gövdesini sınırlar; `Config` tarafından okunur ve özel betikler tarafından devralınır. Geçersiz veya pozitif olmayan değerler varsayılan sınıra döner. |
| `KLIM_HANDOFF_DATA_MAX_BYTES` | `8192` | `lib/audit_manager/config.rb` | Zincir `klim-handoff` zarfındaki `data` nesnesini sınırlar; `1024..65536` kabul edilir, geçersiz veya aralık dışı değerler varsayılana döner. |
| `KLIM_DRAFT_TIMEOUT_SEC` | `120` | `lib/audit_manager/config.rb` | Salt-okunur yerel agent ile AI form taslağı oluşturma zaman aşımı (`AgentDrafter`, saniye, `1..86400`). Geçersiz veya aralık dışı değerler varsayılana döner. |
| `KLIM_COMMIT_USER_NAME` / `KLIM_COMMIT_USER_EMAIL` | tanımlı değil | `lib/audit_manager/worktree_manager.rb` | Yalnızca Klim'in kendi finalize commit'inde kullanılan (bir `worktree_write`/`worktree_autonomous` koşumunun sonunda kalan commit edilmemiş değişiklikler için) opsiyonel commit kimliği sabitleme. Varsayılan olarak bu commit hedef deponun kendi git yapılandırmasını kullanır (yerel > global `user.name`/`user.email` veya `GIT_AUTHOR_*`/`GIT_COMMITTER_*` ortamı); Klim asla kendi yazar kimliğini yerine koymaz ve trailer eklemez. Bunları yalnızca planlı koşumların özel bir bot kimliğiyle commit atması gerektiğinde ayarlayın; her değişken bağımsız uygulanır (boş değerler yok sayılır). |
| `KLIM_NO_COMMIT_TRAILERS` | tanımlı değil | `lib/audit_manager/runner.rb` | Opt-in (varsayılan kapalı) prompt kuralı: `1` (`true`/`yes`/`on`) olduğunda worktree agent prompt'u ayrıca `Co-Authored-By:` / `Signed-off-by:` trailer'larını ve repo commit kimliğini değiştirmeyi yasaklar. Varsayılan olarak Klim agent'lara trailer veya commit kimliği hakkında hiçbir şey söylemez; böylece operatörün kendi global agent talimatları (ör. `Co-Authored-By:` trailer'ı gerektiren kişisel bir `AGENTS.md`) geçerliliğini korur. |
| `KLIM_FETCH_BEFORE_RUN` | tanımlı değil (varsayılan: fetch yok) | `lib/audit_manager/config.rb`, `lib/audit_manager/worktree_manager.rb` | Opt-in güvenlikle ilgili ayar: `1` olduğunda worktree koşumları base ref çözülmeden önce etkisiz (inert) `git fetch --prune origin` çalıştırır; böylece `origin/<branch>` (varsayılan dal için `refs/remotes/origin/HEAD` dahil) upstream commit'lerini alır. Varsayılan olarak fetch yapılmaz; worktree'ler yalnızca yerel ref'lerden kesilir. `klim run --fetch` / `klim chains run --fetch` ile de etkinleştirilir. Fetch sırasında credential helper ve askpass devre dışı bırakılır; hata durumunda düzeltme ipucuyla başarısız bir koşum kaydı oluşturulur. |
| `KLIM_REQUIRE_CLEAN_REPO` | tanımlı değil (varsayılan: yalnızca uyarı) | `lib/audit_manager/config.rb`, `lib/audit_manager/runner.rb` | Opt-in güvenlikle ilgili ayar: varsayılan olarak worktree koşumları kirli çalışma ağacı, varsayılan dal (`origin/HEAD` ya da yerel `HEAD`) dışındaki dal veya güvenilir dal saptanamayan ve worktree tabanı (chain ya da `base_ref` geçersiz kılması yoksa) varsayılan dala ya da `HEAD`'e düşebilen detached HEAD / bilinmeyen dal için yalnızca uyarı verir; `1` olduğunda koşumu reddeder ve worktree kesilmek yerine düzeltme ipucu içeren `error` kaydı kalıcı olarak yazılır (temiz detached HEAD istisna değildir: varsayılan dalı checkout edin veya `KLIM_REQUIRE_CLEAN_REPO=0` ayarlayın). `klim run --require-clean` / `klim chains run --require-clean` ile de etkinleştirilir. Dry-run'da yok sayılır. |
| `KLIM_AUTOCOMMIT` | tanımlı değil (varsayılan: etkin) | `lib/audit_manager/config.rb`, `lib/audit_manager/worktree_manager.rb` | Opt-in güvenlikle ilgili ayar: varsayılan olarak `WorktreeManager#finalize_changes!` kalan değişiklikler için `git add -A` ve `git commit` çalıştırır (`KLIM_RUN_HOOKS=1` olmadıkça `--no-verify` ile depo hook'larını atlar). `0` olduğunda bu commit atlanır; kirli worktree ve dal inceleme için korunur (rapor ve geçmişte `autocommit_skipped`). Agent'ın kendi oluşturduğu commit'ler yine kaydedilir. |
| `KLIM_RUN_HOOKS` | tanımlı değil (varsayılan: kapalı) | `lib/audit_manager/config.rb`, `lib/audit_manager/worktree_manager.rb` | Opt-in güvenlikle ilgili ayar: varsayılan olarak worktree modlarındaki finalize commit `--no-verify` kullanır ve `core.hooksPath` geçersiz kılar, böylece depo hook'ları çalışmaz; `1` olduğunda bunlar bırakılır ve hedef deponun kendi hook'ları çalışır. Etkisiz ortam (filtreler/fsmonitor) ve `commit.gpgsign=false` yine uygulanır. Depo yerel hook kodu çalıştırdığı için yalnızca güvenilen depolarda kullanılmalıdır. |

## Runner tarafından betiklere aktarılan değişkenler

`Runner#run_script`, dry-run modu dışında her `inline` veya `file` betiğini aşağıdaki ortam değişkenleriyle `repo_dir` dizininde çalıştırır; dry-run sırasında özel betikler çalıştırılmaz (`lib/audit_manager/runner.rb`):

| Değişken | Kaynak alan | Açıklama |
|---|---|---|
| `AUDIT_JOB_ID` | `job["id"]` | Çalıştırılan işin benzersiz kimliği. |
| `AUDIT_JOB_NAME` | `job["name"]` | İşin okunabilir adı. |
| `AUDIT_REPO_DIR` | `job["repo_dir"]` | Hedef yerel depo dizininin mutlak yolu. |
| `AUDIT_AGENT_TYPE` | `job["agent_type"]` | Kullanılacak headless agent sağlayıcısı. |
| `AUDIT_AGENT_BIN` | `job["agent_bin"]` veya sağlayıcı varsayılanı | Kullanılacak headless agent CLI yolu veya adı. Windows'ta yanında eşdeğer bir `.ps1` bulunmayan çıplak `.cmd`/`.bat` sarmalayıcıları, `cmd.exe` çok satırlı prompt'ları güvenli taşıyamadığı için çıkış kodu `2` ile kapalı hata (fail closed) verir; eşdeğer bir `.ps1`, yerel `.exe` veya doğrudan asıl giriş noktasını kullanın. |
| `AUDIT_AGY_BIN` | `agent_bin` | `AUDIT_AGENT_BIN` ile aynı çözümlenen agent ikilisini taşıyan eski ad. |
| `AUDIT_AGENT_MODEL` | `job["agent_model"]` | Opsiyonel model tanımlayıcısı. |
| `AUDIT_AGENT_ARGS` | `job["agent_args"]` | Opsiyonel ek CLI bayrakları. |
| `AUDIT_PROMPT` | `job["audit_prompt"]` | İş için tanımlı denetim prompt metni. |
| `KLIM_CHAIN_ID`, `KLIM_CHAIN_RUN_ID`, `KLIM_CHAIN_STEP_INDEX`, `KLIM_CHAIN_TOTAL_STEPS` | `ChainRunner` | Yalnızca iş bir zincirin parçası olarak çalıştığında ayarlanır. |
| `KLIM_CHAIN_INPUT_FILE`, `KLIM_PREV_JOB_ID`, `KLIM_PREV_STATUS`, `KLIM_PREV_REPORT_FILE`, `KLIM_PREV_HANDOFF_FILE`, `KLIM_PREV_WORKTREE_BRANCH` | `ChainRunner` | Önceki zincir adımının girdi/çıktı yapılarının yolları ve meta verileri (`worktree_write` modunda önceki adım değişiklikleri commit ettiğinde `prev_worktree_branch` dahil). |
| `AUDIT_WORKSPACE_MODE`, `AUDIT_WORKTREE_DIR`, `AUDIT_WORKTREE_BRANCH`, `AUDIT_SOURCE_REPO_DIR` | `Runner` | Çalıştırma sırasında ayarlanır; worktree değişkenleri hem `worktree_write` hem de `worktree_autonomous` modunda doldurulur. |
| `AUDIT_BASE_REF` | `Runner` (`worktree[:base_ref]`) | Worktree modlarındaki betik işleri için etkili base ref (devam edilen zincir dalı > önceki adımın worktree dalı > `base_ref` > `HEAD`). |
| `KLIM_CHAIN_PROMPT_PREAMBLE` | `ChainRunner#build_chain_context` | Adım başına hesaplanan betik ortam değişkeni: genişletilmiş zincir düzeyi `prompt_preamble`; gönderilen betikler tarafından prompt'un başına eklenir (`prompt` işlerinde Ruby tarafından eklenir). Operatörün ayarladığı bir değişken değildir. |
| `KLIM_CHAIN_PROMPT_SUFFIX` | `ChainRunner#build_chain_context` | Adım başına hesaplanan betik ortam değişkeni (operatör ayarı değildir): önceki adım bağlamı (kimlikler, durum, rapor yolu, dal, yapılandırılmış handoff JSON'u veya geri dönüş rapor alıntısı) + genişletilmiş zincir düzeyi `prompt_suffix` + `klim-handoff` çıktı sözleşmesi. Özel `inline`/`file` betik işleri bunu ortam değişkeni olarak alır ve yalnızca betik iletirse kullanır (gönderilen betikler bunu yapar); `prompt` işlerinde aynı metin Ruby tarafından otomatik olarak sona eklenir. |

## Sabit varsayılanlar

Source: `lib/audit_manager/config.rb`

| Sabit | Değer | Amaç |
|---|---|---|
| `DEFAULT_TIMEOUT_SEC` | `300` | Varsayılan iş zaman aşımı (saniye, aralık `1..86400`). |
| `DEFAULT_CRON_EXPR` | `0 2 * * *` | Boş bırakılan `cron_expr` alanının varsayılan zamanlaması; ana makinenin **yerel saat diliminde** değerlendirilir (UTC değil; Klim `TZ`/`CRON_TZ` ayarlamaz, yaz saati yerel koşumları kaydırır). `klim schedule preview` yerel crontab / `StartCalendarInterval` / `schtasks /ST HH:MM` çıktısını UTC dönüşümü olmadan gösterir; bkz. [Runbook](/tr/docs/runbook/#cron-saat-dilimi). |
| `DEFAULT_AGENT_TYPE` | `agy` | `AUDIT_DEFAULT_AGENT_TYPE` ayarlı değilken kullanılan sağlayıcı. |
| `DEFAULT_WORKSPACE_MODE` | `read_only` | Güvenli varsayılan; yazma için açıkça `worktree_write` veya `worktree_autonomous` gerekir. |
| `DEFAULT_SOURCE_TYPE` | `prompt` | Varsayılan çalıştırma modu (doğrudan Ruby, betik kabuğu yok). |
| `DEFAULT_HANDOFF_MODE` | `best_effort` | Handoff JSON eksikse zincirde rapor alıntısına düşme. |
| `DEFAULT_JOB_ENABLED` | `false` | Kayıtlı işler açıkça etkinleştirilene kadar duraklatılmıştır. |
| `DEFAULT_CHAIN_ENABLED` | `true` | Zincirler duraklatılmadıkça etkindir. |
| `DEFAULT_CHAIN_STOP_ON_ERROR` | `true` | Zincirler aksini belirtmedikçe başarısız adımda durur. |
| `DEFAULT_CHAIN_MAX_DURATION_SEC` | `0` | Varsayılan zincir duvar saati bütçesi (saniye, `0` = sınırsız). |
| `MAX_CHAIN_DURATION_SEC` | `604800` | En yüksek zincir duvar saati bütçesi (7 gün). |
| `DEFAULT_INLINE_REPORT_MAX_BYTES` | `16384` | Satır içine alınan rapor bağlamı için varsayılan sınır (`KLIM_INLINE_REPORT_MAX_BYTES`). |
| `DEFAULT_HANDOFF_DATA_MAX_BYTES` | `8192` | Zincir handoff `data` nesnesi için varsayılan sınır (`KLIM_HANDOFF_DATA_MAX_BYTES`); kabul edilen aralık `1024..65536`, aralık dışı değerler 8192'ye döner. |
| `DEFAULT_DRAFT_TIMEOUT_SEC` | `120` | Salt-okunur AI form taslağı oluşturma için varsayılan zaman aşımı (`KLIM_DRAFT_TIMEOUT_SEC`). |

## Depo profili belirteçleri (`<data_dir>/repos.json`)

Zincir `prompt_preamble`, `prompt_suffix` ve iş `audit_prompt` metni (betik işlerinde `AUDIT_PROMPT`) `{{token}}` yer tutucularını `{{chain_id}}`, `{{step_index}}`, `{{total_steps}}`, `{{job_id}}` ve geçerli adımın `repos.json` profil belirteçleri `{{repo.gates}}`, `{{repo.base_ref}}`, `{{repo.default_branch}}`, `{{repo.gh_slug}}`, `{{repo.invariants}}`, `{{repo.test_isolation}}` ile genişletir. Dizi belirteçleri `"\n- "` ve baştaki `"- "` ile birleştirilir (ayarlı değilse boş); bilinmeyen veya eksik belirteçler olduğu gibi kalır. Profiller kanonik depo yolu ile anahtarlanır ve isteğe bağlıdır; varsayılan olarak hiçbir profil gönderilmez.

## Kullanıcı veri dizini düzeni (`<data_dir>`)

Tüm yollar `AuditManager::Platform.default_data_dir` ve `AuditManager::Config` tarafından tek yerden tanımlanır; `Config#bootstrap!` ilk çalıştırmada dizinleri ve boş `jobs.json` dosyasını oluşturur, diğer dosyalar ilgili depo/store kullanıldığında tembel (lazy) olarak yazılır:

| Yol | Tür | İçerik |
|---|---|---|
| `<data_dir>/jobs.json` | JSON dizisi | Kayıtlı tüm işler ([Job şeması](/tr/docs/cli-and-api/#job-data_dirjobsjson)). |
| `<data_dir>/prompts.json` | JSON dizisi | Yeniden kullanılabilir prompt kütüphanesi. |
| `<data_dir>/chains.json` | JSON dizisi | Lineer iş zinciri tanımları ([Chain şeması](/tr/docs/cli-and-api/#chain-data_dirchainsjson)). |
| `<data_dir>/repos.json` | JSON nesnesi | Kanonik depo yolu ile anahtarlanan depo profilleri (`base_ref`, `default_branch`, `gh_slug`, `gates`, `invariants`, `test_isolation`); zincir prompt'ları için `{{repo.*}}` belirteçlerini sağlar. |
| `<data_dir>/chains/<id>/latest.json` | JSON | Son `chain_run_id` göstergesi (symlink gerektirmez). |
| `<data_dir>/chains/<id>/runs/<run_id>/manifest.json` | JSON | Zincir koşum özeti ve adım durumları. |
| `<data_dir>/chains/<id>/runs/<run_id>/step-NN-<job_id>/{input.json,handoff.json}` | JSON | Adım başına girdi bağlamı ve ayrıştırılmış `klim-handoff` JSON'u. |
| `<data_dir>/worktrees/` | Geçici Git worktree'leri | `worktree_write` / `worktree_autonomous` işleri için kısa sabit uzunluklu dizin adlı izole çalışma alanları (her koşumdan sonra otomatik temizlenir). |
| `<data_dir>/worktree_meta/<kısa-dizin>.json` | JSON | Worktree manifesti (`worktree_dir`, `job_id`, `branch`, `repo_dir`, `timestamp_tag`, `created_at`); arama ve bayat worktree temizliği için kullanılır. |
| `<data_dir>/scripts/*.sh` (POSIX) / `*.ps1` (Windows) | Çalıştırılabilir betik (`0755`) | Kütüphane betikleri (`ScriptStore`) ve `inline` işlerin eski konumu (geçiş sırasında taşınır). |
| `<data_dir>/scripts/inline/<job_id>.sh` (POSIX) / `.ps1` (Windows) | Çalıştırılabilir betik (`0755`) | `source_type: "inline"` işlerin saklanan betikleri (uzantı `Config.default_script_ext`'ten gelir). |
| `<data_dir>/reports/audit-<job_id>-YYYYMMDD-HHMMSS.md` | Markdown | Tarihli rapor çıktısı. |
| `<data_dir>/reports/audit-<job_id>-YYYYMMDD-HHMMSS.err.log` | Düz metin | `stderr` çıktısı (yalnızca boş değilse oluşturulur). |
| `<data_dir>/reports/latest-<job_id>.md` | Symlink (Windows'ta kopya) | İlgili işin en son üretilen `.md` raporuna işaret eder. |
| `<data_dir>/locks/jobs/<job_id>.lock` | Lock dosyası | İş bazlı non-blocking `flock` (`LOCK_EX \| LOCK_NB`) koşum kilidi. |
| `<data_dir>/locks/chains/<chain_id>.lock` | Lock dosyası | Zincir bazlı non-blocking `flock` koşum kilidi. |
| `<data_dir>/locks/chains.lock` | Lock dosyası | Her zincir koşumu tarafından `LOCK_SH`, `klim chains run --exclusive` tarafından `LOCK_EX` olarak tutulan ve tüm zincir koşumlarını seri hale getiren global non-blocking `flock` kilidi. |
| `<data_dir>/locks/_worktree_gc.lock` | Lock dosyası | `klim gc` koşumlarını seri hale getiren kilit. |
| `klim locks` / `klim locks --prune` | CLI komutu | `<data_dir>/locks/jobs/` ve `<data_dir>/locks/chains/` altındaki aktif ve bayat `<job_id>.lock` / `<chain_id>.lock` dosyalarını inceler; `--prune` doğrulanmış inode üzerinde `LOCK_EX \| LOCK_NB` tutarak yalnızca tutulmayan kilitleri kaldırır ve atlananları raporlar. |
| `<data_dir>/locks/_jobs_store.lock`, `_prompts_store.lock`, `chains.json.lock`, `repos.json.lock`, `_history_store.lock`, `_scripts_store.lock`, `_bootstrap.lock` | Lock dosyaları | Atomik JSON yazımlarını ve ilk çalıştırma bootstrap'ını seri hale getiren dahili depo kilitleri. |
| `<data_dir>/logs/ui-spawn.log` | Log dosyası | UI üzerinden `Process.spawn` ile tetiklenen koşumların stdout/stderr kaydı. |
| `<data_dir>/logs/cron.log` | Log dosyası | Zamanlanmış görevlerin çıktı kaydı. |
| `<data_dir>/history.jsonl` | JSON Lines | Her koşum için tek satır [HistoryRecord](/tr/docs/cli-and-api/#historyrecord-data_dirhistoryjsonl). |
| `<data_dir>/update_check.json` | JSON | 24 saatlik önbelleğe alınmış RubyGems son sürüm kontrol sonucu. |

# frozen_string_literal: true

require_relative "test_helper"

class I18nTest < AuditManagerTestCase
  def test_i18n_canonical_en_and_tr_switching
    # Canonical default locale is English
    assert_equal "en", AuditManager::I18n.locale
    assert_equal "Multi-Repo Job Dashboard", AuditManager::I18n.t("ui.dashboard.heading")
    assert_equal "Çoklu Repo İş Paneli", AuditManager::I18n.t("ui.dashboard.heading", locale: "tr")
    assert_equal "unknown.key", AuditManager::I18n.t("unknown.key")

    # Web UI defaults to English
    get "/"
    assert_equal 200, last_response.status
    assert_includes last_response.body, '<html lang="en"'
    assert_includes last_response.body, "Multi-Repo Job Dashboard"

    # Web UI switches to Turkish via ?lang=tr
    get "/?lang=tr"
    assert_equal 200, last_response.status
    assert_includes last_response.body, '<html lang="tr"'
    assert_includes last_response.body, "Çoklu Repo İş Paneli"

    # Switching back via /lang/en redirects and sets cookie; blocks protocol-relative open redirect
    get "/lang/en", {}, { "HTTP_REFERER" => "https://evil.example//attacker.example/phish" }
    assert_equal 302, last_response.status
    assert_equal "http://127.0.0.1/", last_response.headers["Location"]
    get "/"
    assert_includes last_response.body, '<html lang="en"'

    # PromptStore starts empty regardless of locale (no built-in prompts seeded)
    tr_data = File.join(@tmp_dir, "data_tr")
    tr_cfg = AuditManager::Config.new(data_dir: tr_data)
    AuditManager::I18n.with_locale("tr") do
      assert_empty AuditManager::PromptStore.new(tr_cfg).all
    end

    en_data = File.join(@tmp_dir, "data_en")
    en_cfg = AuditManager::Config.new(data_dir: en_data)
    AuditManager::I18n.with_locale("en") do
      assert_empty AuditManager::PromptStore.new(en_cfg).all
    end
  end

  def test_i18n_detect_from_accept_language_respects_quality_values
    detect = AuditManager::I18n.method(:detect_from_accept_language)

    # q=0 means explicitly unacceptable; the highest-ranked supported locale wins.
    assert_equal "en", detect.call("tr;q=0,en;q=1")
    assert_equal "tr", detect.call("en;q=0.2,tr;q=0.9")
    assert_equal "en", detect.call("de,tr;q=0.5,en;q=0.8")
    assert_equal "tr", detect.call("tr-TR;q=0.7,en-US;q=0.3")

    # A missing q defaults to 1.0, which outranks an explicit lower weight.
    assert_equal "en", detect.call("tr;q=0.9,en")

    # Malformed and out-of-range q values are treated as unacceptable.
    assert_equal "en", detect.call("tr;q=abc,en;q=1")
    assert_equal "en", detect.call("tr;q=1.5,en;q=0.5")
    assert_nil detect.call("fr;q=0")
    assert_nil detect.call("en;q=0,tr;q=0")
    assert_equal "en", detect.call("en")
  end

  def test_dashboard_honors_accept_language_quality_values
    get "/", {}, { "HTTP_ACCEPT_LANGUAGE" => "tr;q=0,en;q=1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, '<html lang="en"'
    assert_includes last_response.body, "Multi-Repo Job Dashboard"

    get "/", {}, { "HTTP_ACCEPT_LANGUAGE" => "en;q=0.2,tr;q=0.9" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, '<html lang="tr"'
    assert_includes last_response.body, "Çoklu Repo İş Paneli"
  end

  def test_i18n_reload_survives_yaml_alias_in_locale
    alias_yml = <<~YAML
      ui:
        dashboard:
          heading: &heading "Alias Heading"
          title: *heading
    YAML
    with_temp_locales("en" => alias_yml, "tr" => alias_yml) do
      assert_equal "Alias Heading", AuditManager::I18n.t("ui.dashboard.heading", locale: "en")
      assert_equal "Alias Heading", AuditManager::I18n.t("ui.dashboard.title", locale: "en")
      assert_equal "Alias Heading", AuditManager::I18n.t("ui.dashboard.heading", locale: "tr")
    end
  end

  def test_i18n_reload_degrades_single_malformed_locale_to_english_fallback
    good_yml = <<~YAML
      ui:
        dashboard:
          heading: "Good Heading"
    YAML
    with_temp_locales("en" => good_yml, "tr" => "ui: [unclosed\n") do
      # The broken Turkish file must not take down the English locale.
      assert_equal "Good Heading", AuditManager::I18n.t("ui.dashboard.heading", locale: "en")
      # Turkish degrades to {} and falls back to the English value.
      assert_equal "Good Heading", AuditManager::I18n.t("ui.dashboard.heading", locale: "tr")
    end
  end

  def test_en_and_tr_locales_have_identical_keys_and_placeholders
    AuditManager::I18n.reload!
    en = AuditManager::I18n.translations["en"]
    tr = AuditManager::I18n.translations["tr"]

    flatten = lambda do |hash, prefix = ""|
      hash.each_with_object({}) do |(key, value), out|
        full = prefix.empty? ? key.to_s : "#{prefix}.#{key}"
        if value.is_a?(Hash)
          out.merge!(flatten.call(value, full))
        else
          out[full] = value.to_s
        end
      end
    end
    en_flat = flatten.call(en)
    tr_flat = flatten.call(tr)

    assert_equal en_flat.keys.sort, tr_flat.keys.sort, "en/tr locale key sets diverged"

    placeholders = ->(text) { text.scan(/%\{(\w+)\}/).flatten.sort }
    (en_flat.keys & tr_flat.keys).each do |key|
      assert_equal placeholders.call(en_flat[key]), placeholders.call(tr_flat[key]),
                   "placeholder names/arity diverged for #{key}"
    end
  end

  def test_browser_strings_are_localized_from_locale_files_without_inline_scripts
    get "/"
    assert_equal 200, last_response.status
    raw = last_response.body
    match = raw.match(/data-i18n="([^"]+)"/)
    refute_nil match, "expected locale bridge on <html>"
    strings = JSON.parse(CGI.unescapeHTML(match[1]))
    assert_equal %w[en], strings.keys, "only the active locale is embedded in data-i18n"
    assert_equal "Pause", strings.dig("en", "poll_pause")
    assert_equal "Worktree write", strings.dig("en", "suggested_mode_worktree_write")
    assert_includes strings.dig("en", "suggested_mode_hint_worktree_write"), "never pushes"
    refute_match(/<script(?![^>]*\bsrc\s*=)/i, raw)

    get "/?lang=tr"
    tr_match = last_response.body.match(/data-i18n="([^"]+)"/)
    refute_nil tr_match
    tr_strings = JSON.parse(CGI.unescapeHTML(tr_match[1]))
    assert_equal %w[tr], tr_strings.keys, "only the active locale is embedded in data-i18n"
    assert_equal "Duraklat", tr_strings.dig("tr", "poll_pause")
    assert_equal "Dil", tr_strings.dig("tr", "language")
    assert_equal "Worktree yazma", tr_strings.dig("tr", "suggested_mode_worktree_write")
  end

  def test_js_translations_merges_active_locale_over_en_fallback
    en_yml = <<~YAML
      ui:
        js:
          only_en: "English only"
          shared: "English shared"
    YAML
    tr_yml = <<~YAML
      ui:
        js:
          shared: "Turkish shared"
    YAML
    with_temp_locales("en" => en_yml, "tr" => tr_yml) do
      tr_js = AuditManager::I18n.js_translations("tr")
      assert_equal %w[tr], tr_js.keys
      assert_equal "Turkish shared", tr_js["tr"]["shared"]
      assert_equal "English only", tr_js["tr"]["only_en"]

      en_js = AuditManager::I18n.js_translations("en")
      assert_equal %w[en], en_js.keys
      assert_equal "English shared", en_js["en"]["shared"]
      assert_equal "English only", en_js["en"]["only_en"]
    end
  end

  def test_js_translations_tolerates_non_hash_ui_js
    en_bad_yml = <<~YAML
      ui:
        js: "hello"
    YAML
    tr_good_yml = <<~YAML
      ui:
        js:
          shared: "Turkish shared"
    YAML
    with_temp_locales("en" => en_bad_yml, "tr" => tr_good_yml) do
      tr_js = AuditManager::I18n.js_translations("tr")
      assert_equal %w[tr], tr_js.keys
      assert_equal "Turkish shared", tr_js["tr"]["shared"]

      en_js = AuditManager::I18n.js_translations("en")
      assert_equal %w[en], en_js.keys
      assert_equal({}, en_js["en"])
    end

    en_good_yml = <<~YAML
      ui:
        js:
          shared: "English shared"
          only_en: "English only"
    YAML
    tr_bad_yml = <<~YAML
      ui:
        js: "hello"
    YAML
    with_temp_locales("en" => en_good_yml, "tr" => tr_bad_yml) do
      tr_js = AuditManager::I18n.js_translations("tr")
      assert_equal %w[tr], tr_js.keys
      assert_equal "English shared", tr_js["tr"]["shared"]
      assert_equal "English only", tr_js["tr"]["only_en"]
    end
  end

  def test_js_translations_returned_strings_do_not_share_cached_values
    en_yml = <<~YAML
      ui:
        js:
          shared: "English shared"
    YAML
    tr_yml = <<~YAML
      ui:
        js:
          shared: "Turkish shared"
    YAML
    with_temp_locales("en" => en_yml, "tr" => tr_yml) do
      first_tr = AuditManager::I18n.js_translations("tr")
      first_tr["tr"]["shared"] << " mutated"
      assert_equal "Turkish shared", AuditManager::I18n.js_translations("tr")["tr"]["shared"]

      first_en = AuditManager::I18n.js_translations("en")
      first_en["en"]["shared"] << " mutated"
      assert_equal "English shared", AuditManager::I18n.js_translations("en")["en"]["shared"]
    end
  end

  def test_i18n_interpolation_keeps_backslashes_and_cross_variable_values
    AuditManager::I18n.with_locale("en") do
      result = AuditManager::I18n.t("ui.jobs.notice_created", name: "Fix a\\1b & %{state}")
      assert_includes result, "Fix a\\1b"
      # A variable's value is not re-scanned as another placeholder.
      assert_includes result, "%{state}"
    end
    assert_equal "Job created: Fix a\\&b",
                 AuditManager::I18n.t("ui.jobs.notice_created", locale: "en", name: "Fix a\\&b")
  end

  def test_shared_foundation_strings_and_intl_locale_are_localized
    assert_equal "en-US", AuditManager::I18n.intl_locale("en")
    assert_equal "tr-TR", AuditManager::I18n.intl_locale("tr-TR")
    assert_equal "en-US", AuditManager::I18n.intl_locale("de")

    assert_equal "2h ago", AuditManager::I18n.t("ui.js.time_hours_ago", locale: "en", count: 2)
    assert_equal "2 saat önce", AuditManager::I18n.t("ui.js.time_hours_ago", locale: "tr", count: 2)
    assert_equal "Please confirm", AuditManager::I18n.t("ui.js.confirm_title", locale: "en")
    assert_equal "Lütfen onaylayın", AuditManager::I18n.t("ui.js.confirm_title", locale: "tr")
    assert_equal "Sort by Duration", AuditManager::I18n.t("ui.dashboard.sort_by", locale: "en", column: "Duration")
    assert_equal "Toggle Menu", AuditManager::I18n.t("nav.toggle_menu", locale: "en")
    assert_equal "Menü aç / kapat", AuditManager::I18n.t("nav.toggle_menu", locale: "tr")

    assert_equal "Show PATH", AuditManager::I18n.t("ui.cron.show_path", locale: "en")
    assert_equal "PATH değerini göster", AuditManager::I18n.t("ui.cron.show_path", locale: "tr")
    assert_equal "1 paused job(s) not included in the generated preview.",
                 AuditManager::I18n.t("ui.cron.excluded_paused_jobs", locale: "en", count: 1)
    assert_equal "1 duraklatılmış iş önerilen zamanlamaya dahil edilmedi.",
                 AuditManager::I18n.t("ui.cron.excluded_paused_jobs", locale: "tr", count: 1)
    assert_equal "Schedule", AuditManager::I18n.t("ui.chains.schedule_label", locale: "en")
    assert_equal "Zamanlama", AuditManager::I18n.t("ui.chains.schedule_label", locale: "tr")
    assert_equal "... diff truncated (showing %{shown} of %{total} lines) ...",
                 AuditManager::I18n.t("ui.cron.diff_truncated", locale: "en")
    assert_includes AuditManager::I18n.t("ui.cron.diff_truncated", locale: "tr"), "%{shown}"
    assert_includes AuditManager::I18n.t("ui.cron.diff_malformed_block", locale: "en"), "malformed managed block"
    assert_includes AuditManager::I18n.t("ui.cron.diff_malformed_block", locale: "tr"), "yönetilen blok"
  end

  def test_js_translations_nil_unknown_symbol_and_regional_locale_inputs
    AuditManager::I18n.with_locale("tr") do
      assert_equal %w[tr], AuditManager::I18n.js_translations(nil).keys, "nil must use the thread locale"
      assert_equal %w[tr], AuditManager::I18n.js_translations("de").keys, "unknown locale must fall back to the thread locale"
    end
    assert_equal %w[en], AuditManager::I18n.js_translations("de").keys
    assert_equal %w[en], AuditManager::I18n.js_translations(nil).keys
    assert_equal %w[tr], AuditManager::I18n.js_translations(:tr).keys, "symbol locales normalize via to_s"
    assert_equal %w[tr], AuditManager::I18n.js_translations("tr-TR").keys, "regional tags normalize to the primary subtag"
    assert_equal %w[tr], AuditManager::I18n.js_translations("TR").keys
    assert_equal "en", AuditManager::I18n.normalize_locale("en-US")
    assert_nil AuditManager::I18n.normalize_locale(:de)
  end

  private

  # Points I18n at a throwaway locales dir so reload-path tests can inject
  # aliases/malformed YAML without touching the gem's shipped locale files.
  def with_temp_locales(files)
    Dir.mktmpdir("klim-locales-test-") do |dir|
      files.each { |name, content| File.write(File.join(dir, "#{name}.yml"), content) }
      original = AuditManager::I18n::LOCALES_DIR
      verbose = $VERBOSE
      begin
        $VERBOSE = nil
        AuditManager::I18n.send(:remove_const, :LOCALES_DIR)
        AuditManager::I18n.const_set(:LOCALES_DIR, dir)
        AuditManager::I18n.reload!
        yield
      ensure
        $VERBOSE = nil
        AuditManager::I18n.send(:remove_const, :LOCALES_DIR)
        AuditManager::I18n.const_set(:LOCALES_DIR, original)
        AuditManager::I18n.reload!
        $VERBOSE = verbose
      end
    end
  end
end

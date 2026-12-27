# frozen_string_literal: true

require_relative "test_helper"

class UiSecurityTest < AuditManagerTestCase
  def test_ui_security_headers_csrf_protection_and_not_found
    get "/"
    assert_equal 200, last_response.status
    assert_equal "DENY", last_response.headers["X-Frame-Options"]
    assert_equal "nosniff", last_response.headers["X-Content-Type-Options"]
    assert_equal "same-origin", last_response.headers["Referrer-Policy"]
    assert_includes last_response.headers["Content-Security-Policy"].to_s, "frame-ancestors 'none'"
    refute_includes last_response.headers["Content-Security-Policy"].to_s, "'unsafe-inline'"

    # Cross-origin POST via Origin, null Origin, Referer, or Sec-Fetch-Site (cross-site/same-site) must be blocked
    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" }, { "HTTP_ORIGIN" => "https://evil.example" }
    assert_equal 403, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]

    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" }, { "HTTP_ORIGIN" => "null" }
    assert_equal 403, last_response.status

    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" },
         { "HTTP_ORIGIN" => nil, "HTTP_REFERER" => "https://evil.example/form" }
    assert_equal 403, last_response.status

    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" }, { "HTTP_SEC_FETCH_SITE" => "cross-site" }
    assert_equal 403, last_response.status

    # Same-site (different origin, same site) fetch metadata must also be blocked
    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" }, { "HTTP_SEC_FETCH_SITE" => "same-site" }
    assert_equal 403, last_response.status

    # Same-origin fetch metadata without Origin/Referer must still succeed
    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" }, { "HTTP_SEC_FETCH_SITE" => "same-origin" }
    assert_equal 200, last_response.status

    # No Origin/Referer/Sec-Fetch-Site at all must fail closed
    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" },
         { "HTTP_ORIGIN" => nil, "HTTP_REFERER" => nil, "HTTP_SEC_FETCH_SITE" => nil }
    assert_equal 403, last_response.status
    assert_equal "application/json", last_response.content_type

    # Different port on loopback must also be blocked
    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" },
         { "HTTP_HOST" => "127.0.0.1:4567", "SERVER_NAME" => "127.0.0.1", "SERVER_PORT" => "4567",
           "HTTP_ORIGIN" => "http://127.0.0.1:9999" }
    assert_equal 403, last_response.status

    # Origin with userinfo must be blocked even when host/port match
    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" },
         { "HTTP_HOST" => "127.0.0.1:4567", "SERVER_NAME" => "127.0.0.1", "SERVER_PORT" => "4567",
           "HTTP_ORIGIN" => "http://evil.example@127.0.0.1:4567" }
    assert_equal 403, last_response.status

    # Origin with mismatched scheme (https vs http) must be blocked even when host/port match
    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" },
         { "HTTP_HOST" => "127.0.0.1:4567", "SERVER_NAME" => "127.0.0.1", "SERVER_PORT" => "4567",
           "HTTP_ORIGIN" => "https://127.0.0.1:4567" }
    assert_equal 403, last_response.status

    # Same-origin loopback (localhost <-> 127.0.0.1 on same port) must succeed
    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" },
         { "HTTP_HOST" => "127.0.0.1:4567", "SERVER_NAME" => "127.0.0.1", "SERVER_PORT" => "4567",
           "HTTP_ORIGIN" => "http://localhost:4567" }
    assert_equal 200, last_response.status

    # Clean 404 for HTML and JSON API
    get "/nonexistent-page"
    assert_equal 404, last_response.status
    assert_includes last_response.body, "Back to Dashboard"

    get "/api/nonexistent-endpoint"
    assert_equal 404, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]
  end

  def test_ui_json_responses_keep_content_type_and_status
    get "/health"
    assert_equal 200, last_response.status
    assert_equal "application/json", last_response.content_type
    assert_equal({ "status" => "ok", "jobs_count" => 0 }, JSON.parse(last_response.body))

    get "/api/status"
    assert_equal 200, last_response.status
    assert_equal "application/json", last_response.content_type

    get "/api/prompts"
    assert_equal 200, last_response.status
    assert_equal "application/json", last_response.content_type

    post "/api/jobs", JSON.generate([]), "CONTENT_TYPE" => "application/json"
    assert_equal 400, last_response.status
    assert_equal "application/json", last_response.content_type
    assert_equal "Request body must be a JSON object.", JSON.parse(last_response.body)["error"]

    post "/api/jobs", JSON.generate({}), "CONTENT_TYPE" => "application/json"
    assert_equal 422, last_response.status
    assert_equal "application/json", last_response.content_type
    assert_equal "No job definitions provided.", JSON.parse(last_response.body)["error"]

    job = {
      "id" => "json-helper-job",
      "name" => "JSON Helper Job",
      "repo_dir" => @repo_dir,
      "source_type" => "prompt",
      "audit_prompt" => "Inspect the repository.",
      "timeout_sec" => 60
    }
    post "/api/jobs", JSON.generate({ "jobs" => [job] }), "CONTENT_TYPE" => "application/json"
    assert_equal 201, last_response.status
    assert_equal "application/json", last_response.content_type
    assert_equal true, JSON.parse(last_response.body)["ok"]

    get "/api/missing"
    assert_equal 404, last_response.status
    assert_equal "application/json", last_response.content_type
    assert_equal "Not found.", JSON.parse(last_response.body)["error"]
  end

  def test_unsafe_request_without_origin_headers_is_rejected
    no_headers = { "HTTP_ORIGIN" => nil, "HTTP_REFERER" => nil, "HTTP_SEC_FETCH_SITE" => nil }

    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" }, no_headers
    assert_equal 403, last_response.status

    # A valid same-origin Referer is still accepted as a fallback.
    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" },
         { "HTTP_ORIGIN" => nil, "HTTP_SEC_FETCH_SITE" => nil, "HTTP_REFERER" => "http://127.0.0.1/form" }
    assert_equal 200, last_response.status
  end

  def test_unsafe_request_with_unknown_fetch_site_is_rejected
    %w[none bogus].each do |site|
      post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" },
           { "HTTP_SEC_FETCH_SITE" => site }
      assert_equal 403, last_response.status
    end
  end

  def test_ui_static_assets_carry_security_headers
    # Static files are served before `before` filters run, so they rely on
    # static_headers instead; the coverage claim must include every modular asset.
    assets = ["/app.js", "/style.css"] +
             Dir.glob(File.expand_path("../public/{js,css}/*", __dir__)).map do |path|
               "/#{path.split("/public/", 2).last}"
             end
    assets.each do |asset|
      get asset
      assert_equal 200, last_response.status, "expected #{asset} to be served"
      assert_equal "DENY", last_response.headers["X-Frame-Options"]
      assert_equal "nosniff", last_response.headers["X-Content-Type-Options"]
      assert_equal "same-origin", last_response.headers["Referrer-Policy"]
      assert_includes last_response.headers["Content-Security-Policy"].to_s, "frame-ancestors 'none'"
      refute_includes last_response.headers["Content-Security-Policy"].to_s, "'unsafe-inline'"
    end
  end

  def test_ui_pages_have_no_inline_scripts_handlers_or_styles
    # Seed one of each record so the edit and list pages render with real rows.
    AuditManager::JobStore.new(@config).save(
      {
        "id" => "inline-check-job",
        "name" => "Inline Check Job",
        "enabled" => false,
        "repo_dir" => @repo_dir,
        "source_type" => "inline",
        "timeout_sec" => "30"
      },
      inline_script: "#!/usr/bin/env bash\necho '# Inline Check'\n",
      creating: true
    )
    AuditManager::PromptStore.new(@config).save(
      {
        "id" => "inline-check-prompt",
        "title" => "Inline Check Prompt",
        "description" => "Seeded for the inline-content sweep.",
        "content" => "Check the repository.\n"
      },
      creating: true
    )
    AuditManager::ScriptStore.new(@config).save(
      "inline-check-script",
      "#!/usr/bin/env bash\necho '# Inline Check Script'\n",
      creating: true
    )
    AuditManager::ChainStore.new(@config).save(
      {
        "id" => "inline-check-chain",
        "name" => "Inline Check Chain",
        "steps" => %w[inline-check-job],
        "cron_expr" => "0 3 * * *",
        "handoff_mode" => "strict",
        "stop_on_error" => true,
        "enabled" => false
      },
      creating: true
    )

    pages = {
      "/" => 200,
      "/jobs/new" => 200,
      "/jobs/inline-check-job/edit" => 200,
      "/prompts" => 200,
      "/prompts/new" => 200,
      "/prompts/inline-check-prompt/edit" => 200,
      "/scripts" => 200,
      "/scripts/new" => 200,
      "/scripts/inline-check-script/edit" => 200,
      "/chains" => 200,
      "/chains/new" => 200,
      "/chains/inline-check-chain/edit" => 200,
      "/reports" => 200,
      "/system" => 200,
      "/logs" => 200,
      "/cron" => 200,
      "/nonexistent-page" => 404
    }

    pages.each do |path, expected_status|
      get path
      assert_equal expected_status, last_response.status, "expected #{path} to render"
      # Bare <script> only: the layout's external defer script has src=.
      refute_match(/<script(?![^>]*\bsrc\s*=)/i, last_response.body, "expected no inline script on #{path}")
      refute_match(/<style\b/i, last_response.body, "expected no <style> on #{path}")
      refute_match(/\son\w+\s*=/i, last_response.body, "expected no on* handler attribute on #{path}")
      refute_match(/\sstyle\s*=/i, last_response.body, "expected no style attribute on #{path}")
    end

    # Confirm dialogs ride on data-confirm for the delegated app.js handler
    get "/cron"
    assert_includes last_response.body, "data-confirm="

    # Job form server data moved to data attributes parsed by app.js
    get "/jobs/new"
    assert_includes last_response.body, 'id="job-form"'
    assert_includes last_response.body, "data-agent-profiles="
    assert_includes last_response.body, "data-prompt-presets="
    assert_includes last_response.body, "data-i18n="
  end

  def test_ui_rejects_non_loopback_host_headers
    evil_host = { "HTTP_HOST" => "evil.example:4567", "SERVER_NAME" => "evil.example", "SERVER_PORT" => "4567" }

    # Safe method with a rebinding Host
    get "/", {}, evil_host
    assert_equal 403, last_response.status

    # Static assets are covered by the same middleware
    get "/app.js", {}, evil_host
    assert_equal 403, last_response.status

    # Rebinding POST: attacker controls both Host and Origin, so the
    # same-origin check alone would pass; the Host check must stop it.
    post "/api/script-check", { content: "#!/usr/bin/env bash\necho ok\n" },
         evil_host.merge("HTTP_ORIGIN" => "http://evil.example:4567", "HTTP_SEC_FETCH_SITE" => "same-origin")
    assert_equal 403, last_response.status

    # Loopback hosts (with and without ports, names and IPs) keep working
    get "/", {}, { "HTTP_HOST" => "localhost:4567", "SERVER_NAME" => "localhost", "SERVER_PORT" => "4567" }
    assert_equal 200, last_response.status

    get "/", {}, { "HTTP_HOST" => "[::1]:4567", "SERVER_NAME" => "[::1]", "SERVER_PORT" => "4567" }
    assert_equal 200, last_response.status

    get "/", {}, { "HTTP_HOST" => "127.0.0.2:4567", "SERVER_NAME" => "127.0.0.2", "SERVER_PORT" => "4567" }
    assert_equal 200, last_response.status
  end

  def test_ui_rejects_forwarded_and_empty_host_headers
    # A loopback Host must not launder a non-loopback forwarded host:
    # HostAuthorization checks X-Forwarded-Host as well as Host.
    get "/", {},
        { "HTTP_HOST" => "127.0.0.1:4567", "SERVER_NAME" => "127.0.0.1", "SERVER_PORT" => "4567",
          "HTTP_X_FORWARDED_HOST" => "evil.example" }
    assert_equal 403, last_response.status

    # Empty Host is not a loopback host either. Rack::Test cannot omit
    # HTTP_HOST (nil falls back to SERVER_NAME), so empty is the
    # expressible form here.
    get "/", {}, { "HTTP_HOST" => "" }
    assert_equal 403, last_response.status
  end

  def test_ui_rejects_trailing_dot_loopback_host_headers
    # Trailing-dot loopback spellings are rejected fail-closed (403),
    # consistent with rack-protection; see SECURITY.md.
    get "/", {}, { "HTTP_HOST" => "localhost.:4567", "SERVER_NAME" => "localhost.", "SERVER_PORT" => "4567" }
    assert_equal 403, last_response.status

    get "/", {}, { "HTTP_HOST" => "127.0.0.1.:4567", "SERVER_NAME" => "127.0.0.1.", "SERVER_PORT" => "4567" }
    assert_equal 403, last_response.status
  end

  def test_ui_host_authorization_allows_all_hosts_for_non_loopback_bind
    assert AuditManager::DashboardApp.loopback_bind?("127.0.0.1")
    assert AuditManager::DashboardApp.loopback_bind?("127.0.0.2")
    assert AuditManager::DashboardApp.loopback_bind?("localhost")
    assert AuditManager::DashboardApp.loopback_bind?("[::1]")
    # Shorthand/numeric loopback spellings Puma accepts but IPAddr rejects;
    # stub getaddrinfo so Windows' resolver differences and real DNS lookups
    # cannot make this OS-dependent or stall the suite.
    shorthand_loopbacks = %w[127.1 2130706433 0x7f000001 0177.0.0.1]
    fake_addrinfo = Struct.new(:ip_address)
    resolver = lambda do |host, *_args|
      ip = shorthand_loopbacks.include?(host) ? "127.0.0.1" : "93.184.216.34"
      [fake_addrinfo.new(ip)]
    end
    Addrinfo.stub(:getaddrinfo, resolver) do
      shorthand_loopbacks.each do |bind|
        assert AuditManager::DashboardApp.loopback_bind?(bind), "expected #{bind} to count as loopback"
      end
      refute AuditManager::DashboardApp.loopback_bind?("0.0.0.0")
      refute AuditManager::DashboardApp.loopback_bind?("192.168.1.10")
      refute AuditManager::DashboardApp.loopback_bind?("example.com")

      previous_bind = AuditManager::DashboardApp.bind
      begin
        AuditManager::DashboardApp.set :bind, "0.0.0.0"
        assert_equal({}, AuditManager::DashboardApp.host_authorization)

        AuditManager::DashboardApp.set :bind, "127.0.0.1"
        refute_empty AuditManager::DashboardApp.host_authorization[:permitted_hosts]

        AuditManager::DashboardApp.set :bind, "127.1"
        refute_empty AuditManager::DashboardApp.host_authorization[:permitted_hosts]
      ensure
        AuditManager::DashboardApp.set :bind, previous_bind
      end
    end
  end

  def test_dashboard_app_sanitizes_error_log_messages_to_one_line
    assert_equal "boom", AuditManager::DashboardApp.sanitize_log_message("boom")
    assert_equal "first second third fourth",
                 AuditManager::DashboardApp.sanitize_log_message("first\nsecond\r\nthird\r\n\r\nfourth")
    assert_equal "a b", AuditManager::DashboardApp.sanitize_log_message("a\rb")
    assert_equal "", AuditManager::DashboardApp.sanitize_log_message(nil)

    sanitized = AuditManager::DashboardApp.sanitize_log_message("line1\nline2\r\nline3")
    refute_includes sanitized, "\n"
    refute_includes sanitized, "\r"

    invalid_sanitized = AuditManager::DashboardApp.sanitize_log_message("a\xFF\nb".dup.force_encoding("UTF-8"))
    refute_includes invalid_sanitized, "\n"
    refute_includes invalid_sanitized, "\r"
    assert_equal 1, invalid_sanitized.lines.count

    # ANSI/OSC escape sequences are stripped whole, not just the ESC byte.
    assert_equal "before RED after",
                 AuditManager::DashboardApp.sanitize_log_message("before \e[31mRED\e[0m after")
    assert_equal "xLINKy",
                 AuditManager::DashboardApp.sanitize_log_message("x\e]8;;https://evil.example\aLINK\e]8;;\ay")
    assert_equal "x", AuditManager::DashboardApp.sanitize_log_message("x\e]8;;https://evil.example")
    assert_equal "a", AuditManager::DashboardApp.sanitize_log_message("a\e")

    # Remaining C0/C1/DEL controls are removed; tab and Unicode line
    # separators become a space so words stay separated.
    assert_equal "abcde", AuditManager::DashboardApp.sanitize_log_message("a\ab\bc\fd\ve")
    assert_equal "abcd", AuditManager::DashboardApp.sanitize_log_message("a\0b\x7Fc\x01d")
    assert_equal "a b", AuditManager::DashboardApp.sanitize_log_message("a\tb")
    assert_equal "a b", AuditManager::DashboardApp.sanitize_log_message("a\u0085b")
    assert_equal "a b c", AuditManager::DashboardApp.sanitize_log_message("a\u2028b\u2029c")

    # Bidi controls (the Unicode Bidi_Control set plus U+FEFF) are stripped
    # so an attacker-influenced path cannot be display-reordered in the log
    # line, while ZWJ/ZWNJ survive for emoji and Indic/Persian/Arabic text.
    assert_equal "reportpdf.exe",
                 AuditManager::DashboardApp.sanitize_log_message("report\u202Epdf.exe")
    assert_equal "abcdef",
                 AuditManager::DashboardApp.sanitize_log_message("a\u202Ab\u202Bc\u202Cd\u202De\u202Ef")
    assert_equal "abcde",
                 AuditManager::DashboardApp.sanitize_log_message("a\u2066b\u2067c\u2068d\u2069e")
    assert_equal "abcde",
                 AuditManager::DashboardApp.sanitize_log_message("a\u200Eb\u200Fc\u061Cd\uFEFFe")
    assert_equal "a\u200Db", AuditManager::DashboardApp.sanitize_log_message("a\u200Db")
    assert_equal "a\u200Cb", AuditManager::DashboardApp.sanitize_log_message("a\u200Cb")

    # Other invisible Cf format characters (ZWSP, word joiner, soft hyphen)
    # are stripped as well, without touching the preserved ZWJ/ZWNJ above.
    assert_equal "Aevil", AuditManager::DashboardApp.sanitize_log_message("A\u200Bevil")
    assert_equal "abc", AuditManager::DashboardApp.sanitize_log_message("a\u200Bb\u2060c")
    assert_equal "abc", AuditManager::DashboardApp.sanitize_log_message("a\u00ADb\u200Bc")

    # Non-UTF-8 input is normalized without raising, frozen input is
    # not mutated, and valid non-UTF-8 text is preserved.
    assert_equal "café",
                 AuditManager::DashboardApp.sanitize_log_message("caf\xE9".dup.force_encoding("ISO-8859-1"))
    frozen = "a\x01b"
    assert_equal "ab", AuditManager::DashboardApp.sanitize_log_message(frozen)
    unfrozen = "a\x01b".dup
    assert_equal "ab", AuditManager::DashboardApp.sanitize_log_message(unfrozen)
    assert_equal "a\x01b", unfrozen

    # Truncated UTF-16 (odd trailing byte) must not raise either: scrub
    # alone raises CompatibilityError there, encode-first does not.
    truncated_utf16 = "boom".encode("UTF-16LE").byteslice(0, 5)
    assert_equal "bo ", AuditManager::DashboardApp.sanitize_log_message(truncated_utf16)
    assert_equal "a b", AuditManager::DashboardApp.sanitize_log_message("a\xFFb".dup.force_encoding("ASCII-8BIT"))

    # Overlong messages are truncated to the cap with an ellipsis,
    # counted in characters so multibyte text stays valid.
    truncated = AuditManager::DashboardApp.sanitize_log_message("x" * 5000)
    assert_equal AuditManager::DashboardApp::LOG_MESSAGE_MAX_CHARS, truncated.length
    assert truncated.end_with?("...")
    assert_predicate truncated, :valid_encoding?
    multibyte_truncated = AuditManager::DashboardApp.sanitize_log_message("é" * 3000)
    assert_equal AuditManager::DashboardApp::LOG_MESSAGE_MAX_CHARS, multibyte_truncated.length
    assert_predicate multibyte_truncated, :valid_encoding?
    assert_equal "y" * AuditManager::DashboardApp::LOG_MESSAGE_MAX_CHARS,
                 AuditManager::DashboardApp.sanitize_log_message("y" * AuditManager::DashboardApp::LOG_MESSAGE_MAX_CHARS)
    # Truncation is counted after stripping, so an ANSI sequence on a
    # message already at the cap does not trigger the ellipsis.
    assert_equal "y" * AuditManager::DashboardApp::LOG_MESSAGE_MAX_CHARS,
                 AuditManager::DashboardApp.sanitize_log_message("#{"y" * AuditManager::DashboardApp::LOG_MESSAGE_MAX_CHARS}\e[31m")
  end

  def test_dashboard_app_logger_falls_back_without_request_or_valid_rack_errors
    # Outside a request lifecycle @request is unset; logger must fall
    # back to $stderr instead of raising NoMethodError.
    app_without_request = AuditManager::DashboardApp.allocate
    assert_instance_of ::Logger, app_without_request.logger
    assert_equal ::Logger::ERROR, app_without_request.logger.level

    previous_stderr = $stderr
    $stderr = StringIO.new
    begin
      app_without_request.logger.error("probe fallback")
      assert_includes $stderr.string, "probe fallback"
    ensure
      $stderr = previous_stderr
    end

    # A rack.errors device without #close is treated by Logger as a
    # filename (TypeError); fall back to $stderr instead. Prove the
    # fallback writes to $stderr, not a null logger that would also
    # pass the instance/level checks.
    write_only = Object.new
    def write_only.write(_message); end
    app_with_exotic = AuditManager::DashboardApp.allocate
    app_with_exotic.instance_variable_set(:@request, Struct.new(:env).new({ "rack.errors" => write_only }))
    assert_instance_of ::Logger, app_with_exotic.logger
    assert_equal ::Logger::ERROR, app_with_exotic.logger.level

    previous_stderr = $stderr
    $stderr = StringIO.new
    begin
      app_with_exotic.logger.error("probe write-only fallback")
      assert_includes $stderr.string, "probe write-only fallback"
    ensure
      $stderr = previous_stderr
    end

    # A missing rack.errors key also falls back to $stderr.
    app_without_key = AuditManager::DashboardApp.allocate
    app_without_key.instance_variable_set(:@request, Struct.new(:env).new({}))
    assert_instance_of ::Logger, app_without_key.logger
    assert_equal ::Logger::ERROR, app_without_key.logger.level

    previous_stderr = $stderr
    $stderr = StringIO.new
    begin
      app_without_key.logger.error("probe missing-key fallback")
      assert_includes $stderr.string, "probe missing-key fallback"
    ensure
      $stderr = previous_stderr
    end

    # Even a $stderr without #close must not make #logger raise: the
    # last-resort null logger drops the line instead of raising.
    previous_stderr = $stderr
    $stderr = write_only
    begin
      fallback_logger = app_without_request.logger
      assert_instance_of ::Logger, fallback_logger
      fallback_logger.error("probe last-resort fallback")
    ensure
      $stderr = previous_stderr
    end
  end

  def test_ui_error_handler_returns_generic_500
    # Probe routes live on a throwaway subclass so the shared DashboardApp
    # route table is never mutated.
    use_probe_app do
      get("/__error_probe__") { raise "probe boom" }
      get("/api/__error_probe__") { raise "probe boom" }
    end

    get "/__error_probe__"
    assert_equal 500, last_response.status
    assert_includes last_response.body, "Internal server error."
    assert_equal "DENY", last_response.headers["X-Frame-Options"]

    get "/api/__error_probe__"
    assert_equal 500, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]
    assert_equal "Internal server error.", JSON.parse(last_response.body)["error"]
  end

  def test_ui_error_handler_logs_single_line_to_rack_errors
    # Sinatra::Base's default FATAL null logger would silently drop the
    # handler's log line, and dump_errors would bypass sanitization with a
    # raw multi-line dump; the handler's sanitized line must be the record.
    refute AuditManager::DashboardApp.dump_errors

    use_probe_app do
      get("/__error_probe_multiline__") { raise "first\nsecond\r\nthird" }
      get("/__error_probe_ansi__") { raise "bad \e[31mred\e[0m #{"x" * 2000}" }
    end

    errors = StringIO.new
    get "/__error_probe_multiline__", {}, { "rack.errors" => errors }
    assert_equal 500, last_response.status
    assert_equal 1, errors.string.lines.count
    assert_includes errors.string, "Unhandled error: RuntimeError: first second third"
    refute_includes errors.string, "first\nsecond"

    # Ordinary requests emit no error log (no access-log noise either).
    errors = StringIO.new
    get "/", {}, { "rack.errors" => errors }
    assert_equal 200, last_response.status
    assert_empty errors.string

    # ANSI escapes and overlong messages are stripped/truncated too:
    # still one line, no ESC byte, "Class: message" prefix intact.
    errors = StringIO.new
    get "/__error_probe_ansi__", {}, { "rack.errors" => errors }
    assert_equal 500, last_response.status
    assert_equal 1, errors.string.lines.count
    assert_includes errors.string, "Unhandled error: RuntimeError: bad red "
    refute_includes errors.string, "\e"
    assert_includes errors.string, "..."
    assert_operator errors.string.length, :<, 1200
  end

  def test_ui_error_handler_returns_generic_500_when_message_raises
    # An exception whose #message raises must not mask the generic 500:
    # evaluating the log line raises before logger.error is even called.
    exploding_message_error = Class.new(StandardError) do
      define_method(:message) { raise "message boom" }
    end
    use_probe_app do
      get("/__error_probe_message_raises__") { raise exploding_message_error }
    end

    get "/__error_probe_message_raises__"
    assert_equal 500, last_response.status
    assert_includes last_response.body, "Internal server error."
    refute_includes last_response.body, "message boom"
  end

  def test_array_query_params_do_not_crash_dashboard_and_reports
    get "/?page[]=1"
    assert_equal 200, last_response.status

    get "/reports?file[]=x"
    assert_equal 403, last_response.status
  end

  def test_bulk_delete_rejects_traversal_and_malformed_params
    secret = File.join(@tmp_dir, "outside-secret.md")
    File.write(secret, "# keep\n")

    ["/etc/passwd", "../../../../etc/passwd", secret, "report_files[foo]"].each do |evil|
      post "/reports/bulk_delete", { "report_files" => [evil] }
      assert_equal 403, last_response.status, "expected 403 for #{evil}"
      assert_path_exists secret
    end

    post "/reports/bulk_delete", { "report_files" => { "foo" => secret } }
    assert_equal 400, last_response.status

    get "/reports?report_files[]=%FF"
    assert_equal 400, last_response.status
  end

  def test_bulk_delete_rejects_nested_hashes_arrays_and_invalid_utf8_in_report_files
    [
      { "report_files" => [{ "foo" => "bar" }] },
      { "report_files" => [{ "foo" => "bar" }, "valid.md"] }
    ].each do |payload|
      post "/reports/bulk_delete", payload
      assert_equal 400, last_response.status, "expected 400 for #{payload.inspect}"
    end

    [
      "report_files[][]=nested.md",
      "report_files[]=%FF"
    ].each do |body|
      post "/reports/bulk_delete", body, { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }
      assert_equal 400, last_response.status, "expected 400 for #{body}"
    end
  end

  def test_bulk_delete_rejects_batches_above_cap_before_path_validation
    limit = AuditManager::Web::Routes::Dashboard::MAX_BULK_DELETE_FILES
    post "/reports/bulk_delete", { "report_files" => ["/etc/passwd"] * (limit + 1) }
    assert_equal 400, last_response.status
    assert_includes last_response.body, limit.to_s
  end

  def test_nested_invalid_utf8_query_params_return_400_with_security_headers
    ["/?page[]=ok&page[]=%FF", "/?foo[bar]=%FF", "/?foo[%FF]=val"].each do |path|
      get path
      assert_equal 400, last_response.status, "expected 400 for #{path}"
      assert_equal "DENY", last_response.headers["X-Frame-Options"]
    end
  end

  def test_oversized_json_request_body_returns_413_and_rewinds_body
    oversized = JSON.generate({ "intent" => "a" * (AuditManager::Web::Helpers::MAX_JSON_BODY_BYTES + 1) })
    ["/api/jobs", "/api/jobs/draft"].each do |route|
      post route, oversized, { "CONTENT_TYPE" => "application/json" }
      assert_equal 413, last_response.status, "expected 413 for #{route}"
      assert_equal false, JSON.parse(last_response.body)["ok"]
    end

    # Direct helper check confirms request.body is rewound even after 413.
    io = StringIO.new(oversized)
    req = Struct.new(:content_type, :body, :params).new("application/json", io, {})
    harness = Object.new
    harness.extend(AuditManager::Web::Helpers)
    harness.define_singleton_method(:request) { req }
    harness.define_singleton_method(:params) { req.params }
    harness.define_singleton_method(:content_type) { |_type| nil }
    harness.define_singleton_method(:status) { |_code| nil }
    harness.define_singleton_method(:halt) { |code, body| throw :halted, [code, body] }

    halted = catch(:halted) { harness.parse_json_or_params }
    assert_equal 413, halted.first
    assert_equal 0, io.pos
  end

  def test_body_data_page_scopes_dashboard_separately_from_reports
    get "/"
    assert_equal 200, last_response.status
    assert_includes last_response.body, '<body data-page="dashboard">'

    get "/reports"
    assert_equal 200, last_response.status
    assert_includes last_response.body, '<body data-page="reports">'
    refute_includes last_response.body, 'data-page="dashboard"'
  end

  def test_json_body_invalid_utf8_returns_400_across_routes
    bodies = [
      "{\"intent\":\"\xFF\"}".b,
      "{\"agent_type\":\"agy\",\"agent_args\":\"--model \xFF\"}".b,
      "{\"id\":\"\xFF\",\"name\":\"x\"}".b
    ]
    routes = ["/api/jobs", "/api/chains/draft", "/api/jobs/draft", "/api/prompts/draft", "/api/scripts/draft"]

    routes.each do |route|
      bodies.each do |body|
        post route, body, { "CONTENT_TYPE" => "application/json" }
        assert_equal 400, last_response.status, "#{route} body=#{body.inspect}"
        assert_equal false, JSON.parse(last_response.body)["ok"]
      end
    end

    # Valid multibyte UTF-8 still parses correctly at the boundary.
    post "/api/jobs", JSON.generate({ "id" => "utf8-api", "name" => "Café ✓",
                                      "repo_dir" => @repo_dir, "source_type" => "prompt",
                                      "audit_prompt" => "café" }), "CONTENT_TYPE" => "application/json"
    assert_equal 201, last_response.status, last_response.body
    assert_equal "Café ✓", AuditManager::JobStore.new(@config).find("utf8-api")["name"]
  end

  def test_shared_foundation_markup_escapes_confirm_and_sort_params_under_csp
    AuditManager::JobStore.new(@config).save(
      {
        "id" => "esc-job",
        "name" => "Audit \"<b>bold</b>\"",
        "enabled" => false,
        "repo_dir" => @repo_dir,
        "source_type" => "prompt",
        "audit_prompt" => "Check the repository."
      },
      creating: true
    )

    get "/jobs"
    assert_equal 200, last_response.status
    body = last_response.body
    assert_includes body, 'id="confirm-dialog"'
    assert_includes body, "data-confirm="
    assert_includes body, "Audit &quot;&lt;b&gt;bold&lt;/b&gt;&quot;"
    refute_includes body, 'data-confirm="Delete job \'Audit "<b>'
    refute_match(/<script(?![^>]*\bsrc\s*=)/i, body)
    refute_match(/\son\w+\s*=/i, body)
    refute_match(/\sstyle\s*=/i, body)

    AuditManager::HistoryStore.new(@config).append(
      { "job_id" => "esc-job", "job_name" => "Esc Job", "status" => "ok",
        "timestamp" => "2026-12-24T10:00:00Z", "duration_sec" => 12.4 }
    )
    get "/?sort=%22%3E%3Cimg%20src%3Dx%3E&sort_dir=asc"
    assert_equal 200, last_response.status
    refute_includes last_response.body, "<img src=x>"
    assert_includes last_response.body, 'aria-sort="ascending"'
  end

  def test_prompt_filter_and_cron_diff_escape_untrusted_content_under_csp
    AuditManager::PromptStore.new(@config).save(
      {
        "id" => "xss-prompt",
        "title" => "Audit <img src=x onerror=alert(1)>",
        "description" => "Check \"quotes\"",
        "content" => "Inspect auth"
      },
      creating: true
    )

    get "/prompts?q=%22%3E%3Cimg%20src%3Dx%20onerror%3Dalert(1)%3E"
    assert_equal 200, last_response.status
    body = last_response.body
    assert_includes body, "No prompts match your filter"
    refute_includes body, "<img src=x onerror=alert(1)>"
    refute_match(/<script(?![^>]*\bsrc\s*=)/i, body)
    refute_match(/\son\w+\s*=/i, body.gsub(/value="[^"]*"/, 'value=""').gsub(/&lt;[^&]*&gt;/, ""))
    refute_match(/\sstyle\s*=/i, body)

    preview_block = AuditManager::Scheduler.new(@config).preview[:stdout]
    injected = preview_block.b.sub(
      "# END KLIM MANAGED BLOCK".b,
      "<img src=x onerror=alert(1)>\n# END KLIM MANAGED BLOCK".b
    )
    ok_status = Struct.new(:success?).new(true)
    Open3.stub(:capture3, ->(*_args, **_kwargs) { [injected.b, "", ok_status] }) do
      get "/cron"
      assert_equal 200, last_response.status
      body = last_response.body
      assert_includes body, 'badge badge-warn">Differs from Preview'
      assert_includes body, "&lt;img src=x onerror=alert(1)&gt;"
      refute_includes body, "<img src=x onerror=alert(1)>"
      refute_match(/<script(?![^>]*\bsrc\s*=)/i, body)
      refute_match(/\son\w+\s*=/i, body.gsub(/value="[^"]*"/, 'value=""').gsub(/&lt;[^&]*&gt;/, ""))
      refute_match(/\sstyle\s*=/i, body)
    end
  end

  def test_security_headers_middleware_covers_dynamic_static_404_and_500
    use_probe_app do
      get("/__headers_500__") { raise "boom" }
    end

    {
      "/" => 200,
      "/style.css" => 200,
      "/nonexistent-security-header-check" => 404,
      "/__headers_500__" => 500
    }.each do |path, expected_status|
      get path
      assert_equal expected_status, last_response.status, "expected #{expected_status} for #{path}"
      AuditManager::DashboardApp::SECURITY_HEADERS.each do |header_name, expected_value|
        assert_equal expected_value, last_response.headers[header_name],
                     "expected #{header_name} on #{path}"
      end
    end
  end

  def test_unified_error_mapping_for_json_encoding_locked_and_not_found
    use_probe_app do
      get("/api/__parse_err__") { raise JSON::ParserError, "bad json" }
      get("/__parse_err__") { raise JSON::ParserError, "bad json" }
      get("/api/__encoding_err__") { raise EncodingError, "bad utf8" }
      get("/api/__locked_err__") { raise AuditManager::JobLockedError, "Job is currently running." }
      get("/__locked_err__") { raise AuditManager::JobLockedError, "Job is currently running." }
    end

    get "/api/__parse_err__"
    assert_equal 400, last_response.status
    assert_equal "application/json", last_response.content_type
    assert_equal({ "ok" => false, "error" => "Invalid JSON request body." }, JSON.parse(last_response.body))

    get "/__parse_err__"
    assert_equal 400, last_response.status
    assert_equal "Invalid JSON request body.", last_response.body

    get "/api/__encoding_err__"
    assert_equal 400, last_response.status
    assert_equal "application/json", last_response.content_type
    assert_equal({ "ok" => false, "error" => "Invalid JSON request body." }, JSON.parse(last_response.body))

    get "/api/__locked_err__"
    assert_equal 409, last_response.status
    assert_equal "application/json", last_response.content_type
    assert_equal({ "ok" => false, "error" => "Job is currently running." }, JSON.parse(last_response.body))

    get "/__locked_err__"
    assert_equal 409, last_response.status
    assert_equal "Job is currently running.", last_response.body

    get "/nonexistent-json-client", {}, { "CONTENT_TYPE" => "application/json" }
    assert_equal 404, last_response.status
    assert_equal "application/json", last_response.content_type
    assert_equal({ "ok" => false, "error" => "Not found." }, JSON.parse(last_response.body))
  end

  def test_request_context_middleware_emits_echoes_sanitizes_and_logs_request_id
    get "/health"
    assert_equal 200, last_response.status
    generated_id = last_response.headers["X-Request-Id"]
    assert_match(/\A[0-9a-f]{16}\z/, generated_id)

    get "/health", {}, { "HTTP_X_REQUEST_ID" => "trace_abc-123.45" }
    assert_equal 200, last_response.status
    assert_equal "trace_abc-123.45", last_response.headers["X-Request-Id"]

    ["bad id with spaces", "evil\r\nInjected: yes", "a" * 65].each do |invalid_id|
      get "/health", {}, { "HTTP_X_REQUEST_ID" => invalid_id }
      assert_equal 200, last_response.status
      replaced = last_response.headers["X-Request-Id"]
      assert_match(/\A[0-9a-f]{16}\z/, replaced)
      refute_equal invalid_id, replaced
    end

    use_probe_app do
      get("/__req_id_500__") { raise "req id boom" }
    end

    errors = StringIO.new
    get "/__req_id_500__", {}, { "HTTP_X_REQUEST_ID" => "req-500-trace", "rack.errors" => errors }
    assert_equal 500, last_response.status
    assert_equal "req-500-trace", last_response.headers["X-Request-Id"]
    assert_includes errors.string, "req_id=req-500-trace"
    assert_includes errors.string, "Unhandled error: RuntimeError: req id boom"
  end

  def test_web_helper_submodules_load_standalone_and_core_aliases_match
    helpers = AuditManager::Web::Helpers
    assert_same AuditManager::Web::Helpers::SecurityHelpers::SAFE_HTTP_METHODS, helpers::SAFE_HTTP_METHODS
    assert_same AuditManager::Web::Helpers::SecurityHelpers::LOOPBACK_HOSTS, helpers::LOOPBACK_HOSTS
    assert_equal AuditManager::Web::Helpers::FormattingHelpers::MAX_DISPLAY_DURATION_SEC, helpers::MAX_DISPLAY_DURATION_SEC

    lib_dir = File.expand_path("../lib", __dir__)
    script = <<~RUBY
      require "audit_manager/web/helpers/security_helpers"
      require "audit_manager/web/helpers/formatting_helpers"
      require "audit_manager/web/helpers/url_helpers"
      obj = Object.new
      obj.extend(AuditManager::Web::Helpers::FormattingHelpers)
      puts obj.h("<b>")
      puts AuditManager::Web::Helpers::SecurityHelpers::SAFE_HTTP_METHODS.join(",")
      puts AuditManager::Web::Helpers::FormattingHelpers::MAX_DISPLAY_DURATION_SEC
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib_dir, "-e", script)
    assert_predicate status, :success?, "helper submodules must load standalone: #{err}"
    lines = out.lines.map(&:strip)
    assert_includes lines[0], "&lt;b&gt;"
    assert_equal "GET,HEAD,OPTIONS", lines[1]
    assert_equal AuditManager::Web::Helpers::FormattingHelpers::MAX_DISPLAY_DURATION_SEC.to_s, lines[2]
  end

  def test_render_error_serves_plain_text_for_html_and_json_for_api
    message = "<img src=x onerror=alert(1)>"
    use_probe_app do
      get("/__render_error_html__") { render_error(409, message) }
      get("/api/__render_error_json__") { render_error(409, message) }
    end

    get "/__render_error_html__"
    assert_equal 409, last_response.status
    assert_equal "text/plain;charset=utf-8", last_response.content_type
    assert_equal message, last_response.body
    assert_equal "nosniff", last_response.headers["X-Content-Type-Options"]

    get "/api/__render_error_json__"
    assert_equal 409, last_response.status
    assert_equal "application/json", last_response.content_type
    assert_equal({ "ok" => false, "error" => message }, JSON.parse(last_response.body))
  end

  def test_api_repo_inspect_handles_non_utf8_configured_root_without_500
    bad_root = "\xFF".dup.force_encoding("UTF-16LE")
    fake_config = Struct.new(:root_dir, :data_dir).new(bad_root, @data_dir)
    fake_config.define_singleton_method(:bootstrap!) { nil }
    empty_job_store = Object.new
    empty_job_store.define_singleton_method(:all) { [] }

    use_probe_app do
      define_method(:config) { fake_config }
      define_method(:job_store) { empty_job_store }
    end

    post "/api/repo-inspect", { "path" => File.join(@tmp_dir, "does-not-exist") }
    assert_equal 200, last_response.status
    assert_equal false, JSON.parse(last_response.body)["exists"]
  end

  private

  # Switches Rack::Test to an isolated Sinatra subclass so probe routes never
  # mutate the shared DashboardApp route table.
  def use_probe_app(&)
    @probe_app = Class.new(AuditManager::DashboardApp)
    @probe_app.set :raise_errors, false
    @probe_app.class_eval(&)
    @_rack_test_sessions = nil
    @_rack_test_current_session = nil
    header "Origin", "http://127.0.0.1"
  end
end

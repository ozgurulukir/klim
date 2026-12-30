# frozen_string_literal: true

require_relative "test_helper"

class UiTest < AuditManagerTestCase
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

    # Jobs page shows latest report link; Dashboard list view shows stderr link and filters work
    get "/jobs"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Latest Report"
    assert_includes last_response.body, "Filter Test Job"

    get "/", { "job_id" => "filter-job", "status" => "ok" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "stderr"
    assert_includes last_response.body, "Filter Test Job"

    get "/", { "job_id" => "filter-job", "status" => "timeout" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "No matching runs found"

    # Running indicator when lock is held + /api/status reports running job
    lock_path = File.join(@config.job_locks_dir, "filter-job.lock")
    File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |f|
      assert f.flock(File::LOCK_EX | File::LOCK_NB)
      get "/"
      assert_equal 200, last_response.status
      assert_includes last_response.body, "live-poll-banner"

      get "/jobs"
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

    # A web edit preserves the CLI-configured report_dir and still ignores
    # any caller-supplied value.
    post "/jobs/cli-external-report", {
      "name" => "CLI External Report Edited",
      "repo_dir" => @repo_dir,
      "source_type" => "prompt",
      "agent_type" => "agy",
      "audit_prompt" => "Check",
      "timeout_sec" => "60",
      "report_dir" => @config.reports_dir
    }
    assert_equal 302, last_response.status
    job = AuditManager::JobStore.new(@config).find("cli-external-report")
    assert_equal "CLI External Report Edited", job["name"]
    assert_equal File.expand_path(external), job["report_dir"]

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
    assert_includes last_response.body, "codex exec [--model MODEL] [ARGS] [-s workspace-write | -s read-only]"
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

    # Dashboard Dry-Run All and Jobs page Duplicate controls
    get "/?per_page=25&page=1"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "Dry-Run All"

    get "/jobs"
    assert_predicate last_response, :ok?
    assert_includes last_response.body, "Duplicate"

    # Localized 404 errors (EN default vs TR)
    get "/jobs/does-not-exist/edit"
    assert_equal 404, last_response.status
    assert_equal "Job not found.", last_response.body

    get "/jobs/does-not-exist/edit?lang=tr"
    assert_equal 404, last_response.status
    assert_equal "İş bulunamadı.", last_response.body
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

    get "/jobs"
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
    assert_match(/<button type="submit" class="btn btn-secondary" disabled title=/, last_response.body)
    assert_match(/<button type="submit" class="btn btn-primary" disabled title=/, last_response.body)
    assert_includes last_response.body, "Dry-Run All Enabled (0)"
    assert_includes last_response.body, "Run All Enabled (0)"

    job_store.save({ "id" => "disabled-job", "name" => "Disabled Job", "enabled" => false, "repo_dir" => @repo_dir,
                     "source_type" => "inline", "timeout_sec" => 15 },
                   inline_script: "#!/usr/bin/env bash\necho ok\n", creating: true)
    get "/"
    assert_match(/<button type="submit" class="btn btn-secondary" disabled title=/, last_response.body)
    assert_match(/<button type="submit" class="btn btn-primary" disabled title=/, last_response.body)
    assert_includes last_response.body, "Dry-Run All Enabled (0)"

    job_store.save({ "id" => "enabled-job", "name" => "Enabled Job", "enabled" => true, "repo_dir" => @repo_dir,
                     "source_type" => "inline", "timeout_sec" => 15 },
                   inline_script: "#!/usr/bin/env bash\necho ok\n", creating: true)
    get "/"
    refute_match(/disabled title="No enabled jobs to run\./, last_response.body)
    assert_match(%r{<button type="submit" class="btn btn-primary">Run All Enabled \(1\)</button>}, last_response.body)
    assert_match(%r{<button type="submit" class="btn btn-secondary">Dry-Run All Enabled \(1\)</button>}, last_response.body)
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
    assert_includes last_response.body, '<span class="log-entry-line num" translate="no">#1</span>'
    assert_includes last_response.body,
                    '<time datetime="2026-12-15T16:00:00+03:00" data-iso="2026-12-15T16:00:00+03:00" ' \
                    'title="2026-12-15 16:00:00 +03:00"'
    assert_includes last_response.body, '<span class="log-line-no num" translate="no">#2</span>'
    assert_includes last_response.body, "data-log-auto-refresh"
    assert_includes last_response.body, 'id="log-poll-state"'
    assert_includes last_response.body, "Auto-refresh"

    # Switching to empty cron.log hides Clear action and shows actionable CTA
    get "/logs?source=cron"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Log file is empty"
    assert_includes last_response.body, "href=\"/cron\""
    refute_includes last_response.body, "/logs/cron/clear"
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

    get "/jobs"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="badge badge-warn" translate="no">worktree_autonomous</span>'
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

  def test_ui_job_form_persists_base_ref_and_renders_field
    store = AuditManager::JobStore.new(@config)
    store.save({
                 "id" => "base-form-job",
                 "name" => "Base Form Job",
                 "repo_dir" => @repo_dir,
                 "source_type" => "prompt",
                 "agent_type" => "claude",
                 "audit_prompt" => "hi",
                 "base_ref" => "origin/main",
                 "timeout_sec" => 30
               }, creating: true)

    get "/jobs/base-form-job/edit"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'id="base_ref"'
    assert_includes last_response.body, 'value="origin/main"'

    params = {
      "id" => "base-form-job",
      "name" => "Base Form Job",
      "enabled" => "1",
      "repo_dir" => @repo_dir,
      "source_type" => "prompt",
      "agent_type" => "claude",
      "audit_prompt" => "hi",
      "workspace_mode" => "read_only",
      "timeout_sec" => "30",
      "cron_expr" => "0 2 * * *",
      "base_ref" => "origin/develop"
    }
    post "/jobs/base-form-job", params
    assert_equal 302, last_response.status
    assert_equal "origin/develop", store.find("base-form-job")["base_ref"]

    # The JSON API allowlist must carry base_ref too (it would otherwise drop silently).
    api_payload = JSON.generate({
                                  "id" => "base-api-job",
                                  "name" => "Base API Job",
                                  "repo_dir" => @repo_dir,
                                  "source_type" => "prompt",
                                  "audit_prompt" => "hi",
                                  "base_ref" => "origin/main",
                                  "timeout_sec" => 30
                                })
    header "Content-Type", "application/json"
    post "/api/jobs", api_payload
    assert_equal 201, last_response.status
    assert_equal "origin/main", store.find("base-api-job")["base_ref"]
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

  def test_log_parser_parses_json_and_text_entries_without_routing
    entries = AuditManager::Web::LogParser.parse_log_entries(
      {
        total_lines: 3,
        lines: [
          JSON.generate("status" => "error", "job_id" => "job-a", "duration_sec" => "12.5", "exit_code" => "3"),
          "plain text line",
          "{\"broken\": "
        ]
      },
      AuditManager::ReportStore.new(@config),
      nil
    )

    assert_equal 3, entries.size
    broken_text, text_entry, json_entry = entries
    assert_equal :text, broken_text[:kind], "malformed JSON falls back to a text entry"
    assert_equal :text, text_entry[:kind]
    assert_equal :json, json_entry[:kind]
    assert_equal "job-a", json_entry[:title]
    assert_in_delta(12.5, json_entry[:duration_sec])
    assert_equal 3, json_entry[:exit_code]
    assert_equal 1, json_entry[:line_number]
  end

  def test_valid_report_path_enforces_allowed_roots_containment
    outside_dir = File.join(@tmp_dir, "outside-reports")
    FileUtils.mkdir_p(outside_dir)
    outside_md = File.join(outside_dir, "secret.md")
    File.write(outside_md, "# Secret\n")

    inside_md = File.join(@config.reports_dir, "audit-valid-20261215-120000.md")
    File.write(inside_md, "# Valid\n")

    inside_txt = File.join(@config.reports_dir, "notes.txt")
    File.write(inside_txt, "not a report\n")

    dashboard = AuditManager::Web::Routes::Dashboard
    refute dashboard.valid_report_path?(outside_md)
    refute dashboard.valid_report_path?(inside_txt)
    assert dashboard.valid_report_path?(inside_md)

    # Confirm out-of-root paths are rejected before File.file? is probed.
    checked = []
    original_file_q = File.method(:file?)
    fake_file_q = lambda do |path|
      checked << path
      original_file_q.call(path)
    end
    File.stub(:file?, fake_file_q) do
      refute dashboard.valid_report_path?(outside_md)
    end
    refute_includes checked, outside_md

    # Escaping symlink inside reports_dir is rejected via realpath containment.
    begin
      escaping_link = File.join(@config.reports_dir, "escape.md")
      File.symlink(outside_md, escaping_link)
      refute dashboard.valid_report_path?(escaping_link)
    rescue NotImplementedError, Errno::EPERM, Errno::EACCES
      # Symlinks unavailable on this host.
    end

    # parse_log_entries clears out-of-root report_file values.
    entries = dashboard.parse_log_entries(
      total_lines: 2,
      lines: [
        JSON.generate("timestamp" => "2026-12-15T12:00:00Z", "status" => "ok", "job_id" => "a", "report_file" => outside_md),
        "  [1] step-one status=ok duration=1.0s handoff=ok report=#{outside_md}"
      ]
    )
    assert_nil entries[0][:report_file]
    assert_nil entries[1][:report_file]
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

  def test_ui_chain_update_preserves_fields_not_on_the_form
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({
                       "id" => "cli-chain",
                       "name" => "CLI Chain",
                       "steps" => ["sample-local-audit"],
                       "handoff_mode" => "strict",
                       "handoff_keys" => ["summary"],
                       "handoff_data_keys" => ["findings"],
                       "prompt_preamble" => "PREAMBLE",
                       "prompt_suffix" => "SUFFIX",
                       "max_duration_sec" => 600
                     }, creating: true)

    post "/chains/cli-chain", {
      "name" => "CLI Chain Edited", "steps" => ["sample-local-audit"],
      "cron_expr" => "", "stop_on_error" => "on", "handoff_mode" => "strict"
    }
    assert_equal 302, last_response.status
    chain = chain_store.find("cli-chain")
    assert_equal "CLI Chain Edited", chain["name"]
    assert_equal true, chain["stop_on_error"]
    assert_equal ["summary"], chain["handoff_keys"]
    assert_equal ["findings"], chain["handoff_data_keys"]
    assert_equal "PREAMBLE", chain["prompt_preamble"]
    assert_equal "SUFFIX", chain["prompt_suffix"]
    assert_equal 600, chain["max_duration_sec"]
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

    # Repeated poll hits the stat-keyed snapshot cache without re-parsing history lines.
    original_parse = JSON.method(:parse)
    guarded_parse = lambda do |text, *args, **kwargs|
      raise "unexpected JSON.parse on unchanged history" if text.to_s.include?("\"job_id\"")

      original_parse.call(text, *args, **kwargs)
    end
    JSON.stub(:parse, guarded_parse) do
      get "/api/status"
    end
    assert_predicate last_response, :ok?
    cached_status = JSON.parse(last_response.body)
    assert_equal 2, cached_status["total_runs"]
    assert_equal "t2", cached_status["last_run_at"]

    # Appending invalidates the snapshot immediately.
    history.append({ "job_id" => "c", "status" => "ok", "timestamp" => "t3" })
    get "/api/status"
    assert_predicate last_response, :ok?
    updated_status = JSON.parse(last_response.body)
    assert_equal 3, updated_status["total_runs"]
    assert_equal "t3", updated_status["last_run_at"]
  end

  def test_api_status_includes_active_runs_for_held_job_and_chain_locks
    create_sample_job("status-job")
    @config.ensure_directories!
    job_lock = File.join(@config.job_locks_dir, "status-job.lock")
    chain_lock = File.join(@config.chain_locks_dir, "status-chain.lock")
    File.write(job_lock, "")
    File.write(chain_lock, "")

    File.open(job_lock, File::RDWR) do |job_holder|
      job_holder.flock(File::LOCK_EX | File::LOCK_NB)
      File.open(chain_lock, File::RDWR) do |chain_holder|
        chain_holder.flock(File::LOCK_EX | File::LOCK_NB)
        get "/api/status"
        assert_predicate last_response, :ok?
        payload = JSON.parse(last_response.body)
        assert_equal([
          { "kind" => "chain", "id" => "status-chain", "lock_file" => chain_lock },
          { "kind" => "job", "id" => "status-job", "lock_file" => job_lock }
        ].sort_by { |e| e["lock_file"] }, payload["active_runs"].sort_by { |e| e["lock_file"] })
        assert_includes payload["running_job_ids"], "status-job"
      end
    end

    get "/api/status"
    assert_predicate last_response, :ok?
    assert_empty JSON.parse(last_response.body)["active_runs"]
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

  def test_ui_new_job_default_repo_dir_prefers_configured_job_then_cwd
    get "/jobs/new"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "value=\"#{Dir.pwd}\""

    create_sample_job("repo-default-source")
    get "/jobs/new"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "value=\"#{@repo_dir}\""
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

  def test_dashboard_routes_take_controlled_error_for_invalid_utf8_store
    # A single invalid byte in jobs.json must not raise ArgumentError during
    # request handling: the store rejects it with a ValidationError, which the
    # shared error handler renders as the same sanitized 500 as any other
    # corrupt store (issue #258). A throwaway subclass with raise_errors=false
    # exposes that production response instead of Sinatra's test-mode re-raise.
    File.binwrite(@config.jobs_file,
                  "[{\"id\":\"bad\",\"name\":\"x\",\"repo_dir\":\"/tmp\",\"agent_type\":\"\xFF\"}]\n".b)

    @probe_app = Class.new(AuditManager::DashboardApp)
    @probe_app.set :raise_errors, false
    @_rack_test_sessions = nil
    @_rack_test_current_session = nil
    header "Origin", "http://127.0.0.1"

    ["/", "/health", "/api/status"].each do |path|
      errors = StringIO.new
      get path, {}, { "rack.errors" => errors }

      assert_equal 500, last_response.status, "#{path} must take the controlled corrupt-store path"
      assert_includes last_response.body, "Internal server error.", path
      assert_includes errors.string, "AuditManager::ValidationError", "#{path} should log a ValidationError"
      refute_includes errors.string, "ArgumentError", "#{path} must not raise ArgumentError"
      refute_includes last_response.body, "invalid byte sequence", "#{path} must not leak internals"
    end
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

  def test_dashboard_poll_state_is_unconditional_and_job_form_has_no_report_dir_input
    get "/"
    assert_equal 200, last_response.status
    assert_match(/<div id="dashboard-poll-state"[^>]*data-total-runs="0"[^>]*data-running-ids=""[^>]*data-last-run-at=""/, last_response.body)

    create_sample_job
    lock_path = File.join(@config.job_locks_dir, "sample-local-audit.lock")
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

  def test_scripts_page_surfaces_system_call_error_instead_of_500
    Dir.stub(:children, ->(*) { raise Errno::EACCES, "Permission denied" }) do
      get "/scripts"
      assert_equal 200, last_response.status
      assert_includes last_response.body, "Permission denied"
    end
  end

  def test_job_new_page_surfaces_script_store_system_call_error_instead_of_500
    Dir.stub(:children, ->(*) { raise Errno::EACCES, "Permission denied" }) do
      get "/jobs/new"
      assert_equal 200, last_response.status
      assert_includes last_response.body, "Permission denied"
    end
  end

  def test_cron_remove_stays_available_when_preview_fails_for_installed_block
    ok_status = Struct.new(:success?).new(true)
    AuditManager::AtomicFile.write_text(
      @config.jobs_file,
      JSON.generate([{ "id" => "bad\nid", "name" => "Broken", "enabled" => true, "cron_expr" => "0 2 * * *" }])
    )

    installed_block = "# BEGIN KLIM MANAGED BLOCK\n0 2 * * * /usr/bin/true\n# END KLIM MANAGED BLOCK\n"
    malformed_block = "# BEGIN KLIM MANAGED BLOCK\n0 2 * * * /usr/bin/true\n"
    [installed_block, malformed_block].each do |content|
      Open3.stub(:capture3, ->(*_args, **_kwargs) { [content, "", ok_status] }) do
        get "/cron"
        assert_equal 200, last_response.status
        body = last_response.body
        assert_includes body, 'badge badge-error">Preview Unavailable'
        assert_includes body, "Diff unavailable while the generated schedule preview cannot be read."
        assert_includes body, "/cron/remove"
      end
    end
  end

  def test_cron_routes_surface_system_call_errors_instead_of_500
    AuditManager::AtomicFile.stub(:with_lock, ->(*_args, **_kwargs) { raise Errno::EACCES, "Permission denied" }) do
      post "/cron/install"
      assert_equal 302, last_response.status
      assert_includes last_response.location, "Permission+denied"

      post "/cron/remove"
      assert_equal 302, last_response.status
      assert_includes last_response.location, "Permission+denied"
    end

    ok_status = Struct.new(:success?).new(true)
    AuditManager::AtomicFile.stub(:load_records, ->(*) { raise Errno::EACCES, "Permission denied" }) do
      Open3.stub(:capture3, ->(*_args, **_kwargs) { ["", "", ok_status] }) do
        get "/cron"
        assert_equal 200, last_response.status
        assert_includes last_response.body, "Permission denied"
      end
    end
  end

  def test_cron_routes_survive_invalid_utf8_user_crontab
    skip "POSIX fake crontab script requires a Unix shell" if AuditManager::Platform.windows?

    # One non-UTF-8 byte in an unrelated crontab comment used to return 500 on
    # every /cron route (issue #268). Drive the real Open3 path through a fake
    # crontab binary so the full read boundary is exercised.
    bin_dir = File.join(@tmp_dir, "bin")
    FileUtils.mkdir_p(bin_dir)
    crontab_path = File.join(bin_dir, "crontab")
    File.binwrite(crontab_path,
                  "#!/bin/sh\nif [ \"$1\" = \"-l\" ]; then printf '# comment \\377\\376\\n'; fi\nexit 0\n".b)
    File.chmod(0o755, crontab_path)
    prev_path = ENV["PATH"]
    ENV["PATH"] = "#{bin_dir}#{File::PATH_SEPARATOR}#{prev_path}"
    begin
      get "/cron"
      assert_equal 200, last_response.status
      assert_includes last_response.body, "invalid UTF-8"
      assert_includes last_response.body, "To fix"
      refute_includes last_response.body, "Internal server error"

      post "/cron/install"
      assert_equal 302, last_response.status
      assert_includes last_response.location, "invalid+UTF-8"

      post "/cron/remove"
      assert_equal 302, last_response.status
      assert_includes last_response.location, "invalid+UTF-8"
    ensure
      ENV["PATH"] = prev_path
    end
  end

  def test_cron_view_and_routes_scrub_invalid_utf8_payloads
    # Defense in depth: even if a scheduler implementation hands back raw
    # undecodable bytes, the view and POST handlers must render them safely.
    bad = "# comment \xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)
    fake = Object.new
    fake.define_singleton_method(:backend) { :crontab }
    fake.define_singleton_method(:preview) { { ok: true, stdout: bad, stderr: "", backend: :crontab } }
    fake.define_singleton_method(:status) { { ok: true, content: bad, error: "", backend: :crontab } }
    fake.define_singleton_method(:install!) { { ok: false, exit_code: 1, stdout: "", stderr: bad, backend: :crontab } }
    fake.define_singleton_method(:remove!) { { ok: false, exit_code: 1, stdout: "", stderr: bad, backend: :crontab } }
    # Sibling UI branch adds install_state; stub keeps this fake compatible after stacking.
    fake.define_singleton_method(:install_state) { |**| { state: :error, diff: nil } }

    AuditManager::Scheduler.stub(:new, fake) do
      get "/cron"
      assert_equal 200, last_response.status
      assert_includes last_response.body, "\uFFFD"

      post "/cron/install"
      assert_equal 302, last_response.status
      assert_includes last_response.location, "%EF%BF%BD"

      post "/cron/remove"
      assert_equal 302, last_response.status
      assert_includes last_response.location, "%EF%BF%BD"
    end
  end

  def test_dashboard_app_bootstraps_once_per_data_dir
    bootstrap_calls = 0
    orig_bootstrap = AuditManager::Config.instance_method(:bootstrap!)
    AuditManager::Config.define_method(:bootstrap!) do |*args, **kwargs|
      bootstrap_calls += 1
      orig_bootstrap.bind_call(self, *args, **kwargs)
    end

    original_bootstrapped_data_dir = AuditManager::DashboardApp.instance_variable_get(:@bootstrapped_data_dir)
    AuditManager::DashboardApp.instance_variable_set(:@bootstrapped_data_dir, nil)
    get "/health"
    assert_equal 200, last_response.status
    get "/api/status"
    assert_equal 200, last_response.status
    get "/api/agents"
    assert_equal 200, last_response.status
    assert_equal 1, bootstrap_calls

    other_data = File.join(@tmp_dir, "other-ui-data")
    ENV["KLIM_DATA_DIR"] = other_data
    ENV["AUDIT_DATA_DIR"] = other_data
    get "/health"
    assert_equal 200, last_response.status
    assert_equal 2, bootstrap_calls
  ensure
    AuditManager::DashboardApp.instance_variable_set(:@bootstrapped_data_dir, original_bootstrapped_data_dir)
    AuditManager::Config.define_method(:bootstrap!, orig_bootstrap) if orig_bootstrap
  end

  def test_api_jobs_batch_preloads_existing_ids_and_skips_intra_batch_duplicates
    create_sample_job("existing-batch-job")
    find_calls = 0
    orig_find = AuditManager::JobStore.instance_method(:find)
    AuditManager::JobStore.define_method(:find) do |*args, **kwargs|
      find_calls += 1
      orig_find.bind_call(self, *args, **kwargs)
    end

    payload = {
      "jobs" => [
        { "id" => "existing-batch-job", "name" => "Existing", "repo_dir" => @repo_dir, "audit_prompt" => "hi" },
        { "id" => "new-batch-job", "name" => "New 1", "repo_dir" => @repo_dir, "audit_prompt" => "hi" },
        { "id" => "new-batch-job", "name" => "New 2", "repo_dir" => @repo_dir, "audit_prompt" => "hi" }
      ]
    }
    post "/api/jobs", JSON.generate(payload), { "CONTENT_TYPE" => "application/json" }

    assert_equal 201, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal true, body["ok"]
    assert_equal(["new-batch-job"], body["created"].map { |j| j["id"] })
    assert_equal ["existing-batch-job", "new-batch-job"], body["skipped_existing"]
    assert_equal 0, find_calls
  ensure
    AuditManager::JobStore.define_method(:find, orig_find) if orig_find
  end

  def test_shared_duration_formatting_across_dashboard_chains_and_logs
    create_sample_job("a")
    history = AuditManager::HistoryStore.new(@config)
    [
      { "job_id" => "a", "status" => "ok", "timestamp" => "2026-12-24T10:00:00Z", "duration_sec" => 811.49 },
      { "job_id" => "a", "status" => "ok", "timestamp" => "2026-12-24T11:00:00Z", "duration_sec" => 1016.06 },
      { "job_id" => "a", "status" => "ok", "timestamp" => "2026-12-24T12:00:00Z", "duration_sec" => 2107.76 },
      { "job_id" => "a", "status" => "ok", "timestamp" => "2026-12-24T13:00:00Z", "duration_sec" => 12.4 }
    ].each { |record| history.append(record) }

    get "/"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "13m 31s"
    assert_includes last_response.body, "16m 56s"
    assert_includes last_response.body, "35m 8s"
    assert_includes last_response.body, "12.4s"
    assert_includes last_response.body, "16m 27s", "average duration must use the same compact format"
    refute_match(%r{\d+(?:\.\d+)?&nbsp;<span[^>]*>s</span>}, last_response.body)

    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "dur-chain", "name" => "Duration Chain", "steps" => ["a"], "enabled" => false })
    run_dir = File.join(chain_store.runs_dir("dur-chain"), "20261224-120000-abcd")
    FileUtils.mkdir_p(run_dir)
    manifest = {
      "chain_run_id" => "20261224-120000-abcd", "started_at" => "2026-12-24T12:00:00Z",
      "status" => "ok", "duration_sec" => 811.49, "steps" => []
    }
    File.write(File.join(run_dir, "manifest.json"), JSON.generate(manifest))
    File.write(File.join(chain_store.chain_dir("dur-chain"), "latest.json"),
               JSON.generate("chain_run_id" => "20261224-120000-abcd"))

    get "/chains"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "13m 31s"

    get "/chains/dur-chain/runs?run_id=20261224-120000-abcd"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "13m 31s"

    log_line = JSON.generate("timestamp" => "2026-12-24T12:00:00Z", "status" => "ok",
                             "job_id" => "a", "duration_sec" => 811.49)
    File.write(File.join(@config.logs_dir, "ui-spawn.log"), "#{log_line}\n")
    get "/logs"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "13m 31s"
  end

  def test_chain_runs_view_shows_incomplete_and_aborted_runs
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "state-chain", "name" => "State Chain", "steps" => ["sample-local-audit"], "enabled" => false })

    incomplete_dir = File.join(chain_store.runs_dir("state-chain"), "20261226-201717-c1d84d")
    FileUtils.mkdir_p(incomplete_dir)
    aborted_dir = File.join(chain_store.runs_dir("state-chain"), "20261226-201718-deadbeef")
    FileUtils.mkdir_p(aborted_dir)
    File.write(File.join(aborted_dir, "manifest.json"), JSON.generate(
                                                          "chain_run_id" => "20261226-201718-deadbeef",
                                                          "started_at" => "2026-12-26T20:17:18Z",
                                                          "status" => "aborted",
                                                          "stop_reason" => "interrupted",
                                                          "steps" => [
                                                            { "step_index" => 1, "job_id" => "sample-local-audit", "status" => "aborted" }
                                                          ]
                                                        ))

    get "/chains/state-chain/runs"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "20261226-201717-c1d84d"
    assert_includes last_response.body, "Incomplete"
    assert_includes last_response.body, "20261226-201718-deadbeef"
    assert_includes last_response.body, "Aborted"

    get "/chains/state-chain/runs?run_id=20261226-201718-deadbeef"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "interrupted"
  end

  def test_dashboard_sortable_recent_runs_columns
    history = AuditManager::HistoryStore.new(@config)
    [
      { "job_id" => "job-a", "job_name" => "job-a", "status" => "ok", "timestamp" => "2026-12-20T10:00:00Z", "duration_sec" => 30.0 },
      { "job_id" => "job-b", "job_name" => "job-b", "status" => "ok", "timestamp" => "2026-12-22T10:00:00Z", "duration_sec" => 900.0 },
      { "job_id" => "job-c", "job_name" => "job-c", "status" => "ok", "timestamp" => "2026-12-21T10:00:00Z", "duration_sec" => 120.0 }
    ].each { |record| history.append(record) }

    row_ids = lambda do
      last_response.body.scan(/class="cell-title">([^<]+)</).flatten
    end

    get "/?view=list"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'aria-sort="descending"'
    assert_equal %w[job-c job-b job-a], row_ids.call, "default sort must be newest first"

    get "/?sort=duration"
    assert_equal 200, last_response.status
    assert_equal %w[job-b job-c job-a], row_ids.call, "duration desc must put the longest run first"
    assert_match(/<th scope="col" class="sortable-col num" aria-sort="descending">/, last_response.body)
    assert_includes last_response.body, "/?view=list&amp;sort=duration&amp;sort_dir=asc"

    get "/?sort=duration&sort_dir=asc"
    assert_equal 200, last_response.status
    assert_equal %w[job-a job-c job-b], row_ids.call, "duration asc must put the shortest run first"
    assert_match(/<th scope="col" class="sortable-col num" aria-sort="ascending">/, last_response.body)

    get "/?sort=time&sort_dir=asc"
    assert_equal 200, last_response.status
    assert_equal %w[job-a job-b job-c], row_ids.call, "time asc must put the oldest run first"

    get "/?job_id=job-b&sort=duration&sort_dir=asc"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'href="/?view=list&amp;job_id=job-b&amp;sort=duration"'

    get "/?sort=unknown&sort_dir=unknown"
    assert_equal 200, last_response.status
    assert_equal %w[job-c job-b job-a], row_ids.call, "invalid sort params must fall back to newest first"
  end

  def test_all_table_headers_declare_column_scope
    create_sample_job("scope-job")
    AuditManager::PromptStore.new(@config).save(
      { "id" => "scope-prompt", "title" => "Scope Prompt", "content" => "Check things.\n" }, creating: true
    )
    AuditManager::ScriptStore.new(@config).save("scope-script", "#!/usr/bin/env bash\necho ok\n", creating: true)
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save(
      { "id" => "scope-chain", "name" => "Scope Chain", "steps" => ["scope-job"], "enabled" => false },
      creating: true
    )
    run_dir = File.join(chain_store.runs_dir("scope-chain"), "20261224-120000-abcd")
    FileUtils.mkdir_p(run_dir)
    manifest = {
      "chain_run_id" => "20261224-120000-abcd", "started_at" => "2026-12-24T12:00:00Z",
      "status" => "ok", "duration_sec" => 12.4, "steps" => []
    }
    File.write(File.join(run_dir, "manifest.json"), JSON.generate(manifest))
    report_path = File.join(@config.reports_dir, "scope-20261224-120000.md")
    File.write(report_path, "# Scope Report\n")

    ["/jobs", "/chains", "/chains/scope-chain/runs", "/prompts", "/scripts", "/reports", "/system"].each do |path|
      get path
      assert_equal 200, last_response.status, "expected #{path} to render"
      headers = last_response.body.scan(/<th\b[^>]*>/)
      refute_empty headers, "expected at least one table header on #{path}"
      headers.each do |tag|
        assert_includes tag, 'scope="col"', "missing scope on #{path}: #{tag}"
      end
    end
  end

  def test_layout_exposes_nav_toggle_confirm_dialog_and_adaptive_theme_color
    get "/"
    assert_equal 200, last_response.status
    body = last_response.body
    assert_includes body, 'id="nav-toggle"'
    assert_includes body, 'aria-controls="main-nav"'
    assert_includes body, 'aria-expanded="false"'
    assert_includes body, 'id="main-nav"'
    assert_includes body, 'id="confirm-dialog"'
    assert_includes body, "data-confirm-cancel"
    assert_includes body, "data-confirm-accept"
    assert_includes body, 'data-intl-locale="en-US"'
    assert_includes body, '<meta name="theme-color" content="#F6F7F9" media="(prefers-color-scheme: light)">'
    assert_includes body, '<meta name="theme-color" content="#0F1520" media="(prefers-color-scheme: dark)">'

    get "/?lang=tr"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'data-intl-locale="tr-TR"'
  end

  def test_dark_theme_component_overrides_follow_base_rules_in_cascade
    css = style_css_source
    dark_blocks = []
    offset = 0
    while (start = css.index("@media (prefers-color-scheme: dark)", offset))
      body_start = css.index("{", start)
      depth = 0
      pos = body_start
      while pos
        depth += 1 if css[pos] == "{"
        depth -= 1 if css[pos] == "}"
        break if depth.zero?

        pos += 1
      end
      dark_blocks << css[(body_start + 1)...pos]
      offset = pos + 1
    end

    assert_operator dark_blocks.size, :>=, 2, "expected token and component dark blocks"
    assert_match(/\A\s*:root\s*\{/, dark_blocks.first, "first dark block should only override :root tokens")

    override_start = css.rindex("@media (prefers-color-scheme: dark)")
    component_overrides = dark_blocks.last
    base_selectors = [".alert-success", ".alert-error", ".alert-warn", ".alert-close:hover",
                      ".log-tab:hover", ".log-toolbar", ".chain-handoff-box"]
    base_selectors.each do |selector|
      assert_includes component_overrides, selector, "dark override missing #{selector}"
      base_pos = css.index(/^\s*#{Regexp.escape(selector)}\s*\{/)
      assert base_pos && base_pos < override_start,
             "dark override block must come after base #{selector} rule so it wins the cascade"
      dark_blocks[0...-1].each do |block|
        refute_includes block, selector, "dark override for #{selector} must not precede base rules"
      end
    end

    active_start = css.index(".btn-secondary.is-active")
    assert active_start && active_start > css.index(".btn-secondary {"),
           "active secondary button rule must follow the base .btn-secondary rule"
    assert_match(/\.btn-secondary\.is-active[^{]*\{[^}]*background:\s*var\(--accent-soft\);[^}]*border-color:\s*var\(--accent\);[^}]*color:\s*var\(--accent\);/m, css)
    assert_includes css, "summary:focus-visible", "disclosure summaries need a focus-visible ring"
    assert_match(/\.table-wrap\s*\{[^}]*padding:\s*[1-9]\d*px 20px;/m, css,
                 "table wrap needs vertical padding so the row menu focus ring is not clipped")

    narrow_css = css[/@media \(max-width: 768px\)\s*\{.*?\n\}/m]
    assert_match(/\.js \.nav-toggle\s*\{\s*margin-left:\s*0;\s*align-self:\s*flex-end;/,
                 narrow_css, "narrow nav toggle must align right in a column topbar")
  end

  def test_modular_frontend_assets_are_served_with_expected_content_types
    layout = File.read(File.expand_path("../views/layout.erb", __dir__))
    scripts = layout.scan(%r{<script src="(/[^"]+)" defer></script>}).flatten
    index = File.read(File.expand_path("../public/style.css", __dir__))
    imports = index.scan(/@import "([^"]+)";/).flatten

    scripts.each do |src|
      get src
      assert_equal 200, last_response.status, "expected script #{src} to be served"
      assert_includes last_response.headers["Content-Type"], "javascript"
    end
    imports.each do |rel|
      get "/#{rel}"
      assert_equal 200, last_response.status, "expected stylesheet #{rel} to be served"
      assert_includes last_response.headers["Content-Type"], "css"
    end
  end

  def test_reports_archive_pagination_stderr_badge_and_bulk_delete
    AuditManager::JobStore.new(@config).save(
      {
        "id" => "bulk-job", "name" => "Bulk Job", "enabled" => false,
        "repo_dir" => @repo_dir, "source_type" => "prompt",
        "audit_prompt" => "Check", "timeout_sec" => 30
      }
    )
    reports_dir = File.join(@config.data_dir, "reports")
    FileUtils.mkdir_p(reports_dir)
    base_time = Time.utc(2026, 12, 1, 12, 0, 0)
    created = (0..25).map do |n|
      path = File.join(reports_dir, format("audit-bulk-job-20261201-%02d0000.md", n))
      File.write(path, "# Report #{n}\n")
      File.utime(base_time + n, base_time + n, path)
      path
    end
    File.write(created.last.sub(/\.md\z/, ".err.log"), "warning line\n")
    File.symlink(File.basename(created.last), File.join(reports_dir, "latest-bulk-job.md")) unless AuditManager::Platform.windows?

    get "/reports"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Latest for job"
    assert_includes last_response.body, "stderr 13 B"
    assert_match(%r{class="metric-value num text-muted">1</div>}, last_response.body)
    assert_includes last_response.body, "data-reports-select-all"
    assert_includes last_response.body, 'form="reports-bulk-delete-form"'
    assert_includes last_response.body, "Showing 1–25 of 26"
    assert_match(%r{id="reports-heading">Generated Reports <span class="count-pill num">26</span>}, last_response.body)

    # Pagination preserves filter params in links and the bulk-delete form.
    get "/reports", { "q" => "audit-bulk", "page" => "2" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Showing 26–26 of 26"
    assert_includes last_response.body, 'href="/reports?q=audit-bulk">Previous'
    assert_match(%r{id="reports-heading">Generated Reports <span class="count-pill num">26</span>}, last_response.body)
    assert_includes last_response.body, '<input type="hidden" name="q" value="audit-bulk">'
    assert_includes last_response.body, '<input type="hidden" name="page" value="2">'

    # Bulk delete validates all paths before deleting anything.
    post "/reports/bulk_delete", { "report_files" => [created.last, "/etc/passwd"] }
    assert_equal 403, last_response.status
    assert_path_exists created.last

    post "/reports/bulk_delete", { "report_files" => [created.last, created[0]], "q" => "audit-bulk", "page" => "2" }
    assert_equal 302, last_response.status
    refute_path_exists created.last
    refute_path_exists created.last.sub(/\.md\z/, ".err.log")
    refute_path_exists created[0]
    assert_path_exists created[1]
    assert_includes last_response.location, "/reports?q=audit-bulk&page=2&notice="
    assert_includes URI.decode_www_form_component(last_response.location), "Deleted 2 reports."

    # A file vanishing between validation and deletion reports the actual count.
    original_file_delete = File.method(:delete)
    missing_delete = lambda do |path|
      raise Errno::ENOENT, path if path == created[2]

      original_file_delete.call(path)
    end
    File.stub(:delete, missing_delete) do
      post "/reports/bulk_delete", { "report_files" => [created[2], created[3]] }
    end
    assert_equal 302, last_response.status
    refute_path_exists created[3]
    assert_includes URI.decode_www_form_component(last_response.location), "Deleted 1 of 2 reports"

    post "/reports/bulk_delete", {}
    assert_equal 400, last_response.status
  end

  def test_dashboard_hides_empty_stderr_link_and_localizes_time_titles
    create_sample_job("stderr-link-job")
    reports_dir = File.join(@config.data_dir, "reports")
    FileUtils.mkdir_p(reports_dir)
    empty_report = File.join(reports_dir, "audit-stderr-link-job-20261220-100000.md")
    File.write(empty_report, "# Empty stderr\n")
    empty_err = empty_report.sub(/\.md\z/, ".err.log")
    File.write(empty_err, "")
    full_report = File.join(reports_dir, "audit-stderr-link-job-20261221-100000.md")
    File.write(full_report, "# With stderr\n")
    full_err = full_report.sub(/\.md\z/, ".err.log")
    File.write(full_err, "boom\n")

    history = AuditManager::HistoryStore.new(@config)
    [
      { "job_id" => "stderr-link-job", "job_name" => "Sample Local Repo Audit", "status" => "error",
        "timestamp" => "2026-12-20T10:00:00Z", "report_file" => empty_report },
      { "job_id" => "stderr-link-job", "job_name" => "Sample Local Repo Audit", "status" => "error",
        "timestamp" => "2026-12-21T10:00:00Z", "report_file" => full_report }
    ].each { |record| history.append(record) }

    get "/"
    assert_equal 200, last_response.status
    body = last_response.body
    refute_includes body, URI.encode_www_form_component(empty_err)
    assert_includes body, URI.encode_www_form_component(full_err)
    assert_includes body,
                    '<time datetime="2026-12-21T10:00:00Z" data-iso="2026-12-21T10:00:00Z" ' \
                    'title="2026-12-21 10:00:00 +00:00"'

    get "/?lang=tr"
    assert_equal 200, last_response.status
    assert_includes last_response.body,
                    '<time datetime="2026-12-21T10:00:00Z" data-iso="2026-12-21T10:00:00Z" ' \
                    'title="21.12.2026 10:00:00 +00:00"'
  end

  def test_dashboard_status_chips_filter_runs_and_row_actions_use_disclosure
    create_sample_job("chip-job")
    history = AuditManager::HistoryStore.new(@config)
    [
      { "job_id" => "chip-job", "job_name" => "Chip Job", "status" => "error", "timestamp" => "2026-12-20T10:00:00Z",
        "dirty_tree" => true, "worktree_branch" => "klim/chip-job/1", "changed_files_count" => 5 },
      { "job_id" => "chip-job", "job_name" => "Chip Job", "status" => "timeout", "timestamp" => "2026-12-21T10:00:00Z" },
      { "job_id" => "chip-job", "job_name" => "Chip Job", "status" => "skipped_locked", "timestamp" => "2026-12-22T10:00:00Z" },
      { "job_id" => "other-job", "job_name" => "Other Job", "status" => "error", "timestamp" => "2026-12-23T10:00:00Z" }
    ].each { |record| history.append(record) }

    get "/"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'href="/?view=list&amp;status=error"'
    assert_includes last_response.body, 'href="/?view=list&amp;status=timeout"'
    assert_includes last_response.body, 'href="/?view=list&amp;status=skipped_locked"'
    assert_match(%r{<a class="chip text-err"\s+href="/\?view=list&amp;status=error".*?<span class="num">2</span>}m,
                 last_response.body, "unfiltered chip counts must include other jobs")

    get "/?view=list"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="status-note">dirty tree</span>'
    assert_includes last_response.body, 'class="status-note" translate="no"'
    assert_includes last_response.body, "worktree: 5f"
    refute_includes last_response.body, 'class="badge badge-warn">dirty tree</span>'

    get "/jobs"
    assert_equal 200, last_response.status
    assert_includes last_response.body, '<details class="row-actions-menu">'
    assert_includes last_response.body, 'aria-label="More actions for Sample Local Repo Audit"'
    assert_includes last_response.body, 'data-confirm="Delete job &#39;Sample Local Repo Audit&#39;?"'

    get "/?job_id=chip-job"
    assert_equal 200, last_response.status
    assert_match(%r{<a class="chip text-err"\s+href="/\?view=list&amp;job_id=chip-job&amp;status=error".*?<span class="num">1</span>}m,
                 last_response.body, "chip counts must respect the active job filter")

    get "/?status=error"
    assert_equal 200, last_response.status
    assert_match(%r{<a class="chip text-err is-active"\s+href="/\?view=list"\s+aria-current="true"}, last_response.body,
                 "active status chip must toggle the status filter off")
    assert_includes last_response.body, "dirty tree"

    get "/?job_id=chip-job&status=error"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'href="/?view=list&amp;job_id=chip-job"',
                    "clearing the status filter must keep the job filter"

    get "/?status=timeout"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Timed Out"
    refute_includes last_response.body, "dirty tree"

    get "/?view=list&status=bogus"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Timed Out", "unknown status must fall back to no filter"
    assert_includes last_response.body, "dirty tree", "unknown status must fall back to no filter"
    refute_includes last_response.body, 'aria-current="true"'
  end

  def test_dashboard_filters_and_summarizes_interrupted_runs
    create_sample_job("interrupted-job")
    history = AuditManager::HistoryStore.new(@config)
    [
      { "job_id" => "interrupted-job", "job_name" => "Interrupted Job", "status" => "interrupted",
        "timestamp" => "2026-12-24T10:00:00Z" },
      { "job_id" => "interrupted-job", "job_name" => "Interrupted Job", "status" => "ok",
        "timestamp" => "2026-12-25T10:00:00Z" }
    ].each { |record| history.append(record) }

    get "/"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'href="/?view=list&amp;status=interrupted"'
    assert_match(%r{<a class="chip text-warn"\s+href="/\?view=list&amp;status=interrupted".*?<span class="num">1</span>}m,
                 last_response.body, "interrupted chip must show the interrupted count")
    assert_includes last_response.body, "Interrupted Job", "interrupted runs belong in needs attention"

    get "/?view=list"
    assert_equal 200, last_response.status
    assert_includes last_response.body, '<option value="interrupted" >Interrupted (interrupted)</option>'
    assert_includes last_response.body, '<h2 id="history-heading">Recent Runs <span class="count-pill num">2</span></h2>'

    get "/?view=list&status=interrupted"
    assert_equal 200, last_response.status
    assert_match(%r{<option value="interrupted"\s+selected>Interrupted \(interrupted\)</option>}, last_response.body)
    assert_includes last_response.body, '<h2 id="history-heading">Recent Runs <span class="count-pill num">1</span></h2>'
    assert_includes last_response.body, '<span class="badge badge-timeout">Interrupted</span>'
    refute_includes last_response.body, '<span class="badge badge-ok">Succeeded</span>'
  end

  def test_format_duration_normalizes_rounding_zero_and_unsafe_numerics
    formatter = Object.new.extend(AuditManager::Web::Helpers)
    assert_equal "0.0s", formatter.format_duration(0)
    assert_equal "0.0s", formatter.format_duration(-0.0)
    assert_equal "0.0s", formatter.format_duration(0.04)
    assert_equal "12.4s", formatter.format_duration(12.4)
    assert_equal "59.4s", formatter.format_duration(59.4)
    assert_equal "1m", formatter.format_duration(59.96)
    assert_equal "1m", formatter.format_duration(60)
    assert_equal "13m 31s", formatter.format_duration(811.49)
    assert_equal "1h 5m 3s", formatter.format_duration(3903.2)
    assert_equal "1d", formatter.format_duration(86_400)
    assert_equal "1d 1h", formatter.format_duration(90_000)
    assert_equal "1d 1h 1m 1s", formatter.format_duration(90_061)
    assert_equal "3650d", formatter.format_duration(Float::MAX)

    [nil, "", "abc", "12.5", "0x10", -1, -0.1, Float::NAN, Float::INFINITY, -Float::INFINITY, 10**400, { "a" => 1 }].each do |bad|
      assert_nil formatter.format_duration(bad), "expected nil for #{bad.inspect}"
    end
  end

  def test_prompt_library_search_filters_and_preserves_query_params
    store = AuditManager::PromptStore.new(@config)
    store.save({ "id" => "en-audit", "title" => "Security Audit", "description" => "Check auth", "content" => "Audit SQL" }, creating: true)
    store.save({ "id" => "tr-denetim", "title" => "Güvenlik Denetimi", "description" => "Yetki kontrolü", "content" => "SQL incele" }, creating: true)
    store.save({ "id" => "istanbul-rapor", "title" => "İstanbul Raporu", "description" => "icerik ozeti", "content" => "icerik govde" }, creating: true)

    get "/prompts"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'action="/prompts" method="get" class="filter-form"'
    assert_includes last_response.body, 'class="filter-search-input"'
    assert_includes last_response.body, "Security Audit"
    assert_includes last_response.body, "Güvenlik Denetimi"

    get "/prompts", { "q" => "denetim", "notice" => "Saved" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Güvenlik Denetimi"
    refute_includes last_response.body, "Security Audit"
    assert_includes last_response.body, "Showing 1 of 3 prompts"
    assert_includes last_response.body, 'href="/prompts">Clear Filters</a>'
    assert_includes last_response.body, 'type="hidden" name="notice" value="Saved"'

    # Turkish dotted/dotless I folds on both query and haystack.
    get "/prompts", { "q" => "istanbul" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "İstanbul Raporu"
    refute_includes last_response.body, "Security Audit"

    get "/prompts", { "q" => "ıcerik" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "İstanbul Raporu"
    refute_includes last_response.body, "Security Audit"

    get "/prompts", { "q" => "yetki" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Güvenlik Denetimi"
    refute_includes last_response.body, "Security Audit"

    get "/prompts", { "q" => "no-such-prompt" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "No prompts match your filter"
    assert_includes last_response.body, 'href="/prompts">Clear Filters</a>'

    # Clear-filter links preserve the lang param (both toolbar and empty state).
    get "/prompts", { "q" => "denetim", "lang" => "tr" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'href="/prompts?lang=tr">'

    get "/prompts", { "q" => "no-such-prompt", "lang" => "tr" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'href="/prompts?lang=tr">'

    # A field carrying invalid UTF-8 (e.g. decoded from a lone-surrogate
    # JSON escape by another parser) must not raise from the q filter.
    bad_title = "Bozuk \xFF başlık".dup.force_encoding(Encoding::UTF_8)
    fake_store = Object.new
    fake_store.define_singleton_method(:all) do
      [
        { "id" => "good-one", "title" => "Temiz Prompt", "description" => "", "content" => "temiz icerik\n", "updated_at" => nil },
        { "id" => "bad-one", "title" => bad_title, "description" => "", "content" => "baska\n", "updated_at" => nil }
      ]
    end
    AuditManager::PromptStore.stub(:new, ->(_cfg) { fake_store }) do
      get "/prompts", { "q" => "temiz" }
      assert_equal 200, last_response.status
      assert_includes last_response.body, "Temiz Prompt"
    end
  end

  def test_cron_install_states_diff_excluded_jobs_and_path_disclosure
    AuditManager::JobStore.new(@config).save(
      {
        "id" => "cron-active", "name" => "Active", "enabled" => true, "repo_dir" => @repo_dir,
        "source_type" => "prompt", "audit_prompt" => "Check", "cron_expr" => "0 2 * * *"
      }, creating: true
    )
    AuditManager::JobStore.new(@config).save(
      {
        "id" => "cron-paused", "name" => "Paused", "enabled" => false, "repo_dir" => @repo_dir,
        "source_type" => "prompt", "audit_prompt" => "Check", "cron_expr" => "0 4 * * *"
      }, creating: true
    )
    AuditManager::ChainStore.new(@config).save(
      { "id" => "cron-chain", "name" => "Paused Chain", "steps" => ["cron-active"], "cron_expr" => "0 5 * * *", "enabled" => false },
      creating: true
    )

    preview_block = AuditManager::Scheduler.new(@config).preview[:stdout]
    ok_status = Struct.new(:success?).new(true)
    fail_status = Struct.new(:success?).new(false)

    # Empty crontab: not installed, diff explains empty current, PATH collapsed.
    Open3.stub(:capture3, ->(*_args, **_kwargs) { ["", "", ok_status] }) do
      get "/cron"
      assert_equal 200, last_response.status
      body = last_response.body
      assert_includes body, 'badge badge-neutral">Not Installed'
      assert_includes body, "No managed block installed yet."
      refute_includes body, '<details class="cron-path-details">'
      assert_includes body, "1 paused job(s) not included in the generated preview."
      assert_includes body, "1 disabled scheduled chain(s) not included in the generated preview."
      refute_includes body, "/cron/remove"
      # PATH and KLIM_DATA_DIR must not leak into the crontab preview block;
      # they are isolated inside the per-data-dir cron-run.sh launcher.
      visible_preview = body[%r{<pre id="cron-preview-code"[^>]*>(.*?)</pre>}m, 1].to_s
      refute_empty visible_preview
      refute_includes visible_preview, "PATH="
      refute_includes visible_preview, "KLIM_DATA_DIR="
      assert_includes visible_preview, "cron-run.sh"
    end

    # Identical managed block: up to date, no diff.
    Open3.stub(:capture3, ->(*_args, **_kwargs) { [preview_block, "", ok_status] }) do
      get "/cron"
      assert_equal 200, last_response.status
      body = last_response.body
      assert_includes body, 'badge badge-ok">Up to Date'
      assert_includes body, "No differences between the generated preview and the installed managed block."
      assert_includes body, "/cron/remove"
      refute_includes body, "cron-diff-block"
    end

    # Outdated managed block: differs state with +/- unified diff lines.
    stale_block = preview_block.sub("0 2 * * *", "0 3 * * *")
    Open3.stub(:capture3, ->(*_args, **_kwargs) { [stale_block, "", ok_status] }) do
      get "/cron"
      assert_equal 200, last_response.status
      body = last_response.body
      assert_includes body, 'badge badge-warn">Differs from Preview'
      assert_includes body, "-0 3 * * *"
      assert_includes body, "+0 2 * * *"
      assert_includes body, "@@ -1,3 +1,3 @@"
      assert_includes body, "/cron/remove"
    end

    # Read error: distinct error badge, never "Not Installed" or Remove.
    Open3.stub(:capture3, ->(*_args, **_kwargs) { ["", "Permission denied", fail_status] }) do
      get "/cron"
      assert_equal 200, last_response.status
      body = last_response.body
      assert_includes body, 'badge badge-error">Status Unavailable'
      assert_includes body, "Permission denied"
      refute_includes body, 'badge badge-neutral">Not Installed'
      refute_includes body, "/cron/remove"
    end
  end

  def test_cron_unbalanced_markers_and_preview_failure_render_safely
    ok_status = Struct.new(:success?).new(true)
    unclosed = "# BEGIN KLIM MANAGED BLOCK\n0 2 * * * /usr/bin/true\n"
    legacy_unclosed = "# BEGIN AGY-AUDIT-MANAGER\n0 2 * * * /usr/bin/true\n"
    mismatched = "# BEGIN KLIM MANAGED BLOCK\n0 2 * * * /usr/bin/true\n# END AGY-AUDIT-MANAGER\n"

    # Unbalanced/mismatched markers in either family are malformed blocks:
    # Status Unavailable with an explanatory panel, never "Not Installed".
    [unclosed, legacy_unclosed, mismatched].each do |content|
      Open3.stub(:capture3, ->(*_args, **_kwargs) { [content, "", ok_status] }) do
        get "/cron"
        assert_equal 200, last_response.status
        body = last_response.body
        assert_includes body, 'badge badge-error">Status Unavailable'
        assert_includes body, "malformed managed block (unbalanced or mismatched markers)"
        refute_includes body, 'badge badge-neutral">Not Installed'
        refute_includes body, "No managed block installed yet."
        refute_includes body, "cron-diff-block"
        assert_includes body, "/cron/remove"
      end
    end

    # A preview failure (invalid hand-edited job id) must not be reported as a
    # scheduler status failure.
    AuditManager::AtomicFile.write_text(
      @config.jobs_file,
      JSON.generate([{ "id" => "bad\nid", "name" => "Broken", "enabled" => true, "cron_expr" => "0 2 * * *" }])
    )
    Open3.stub(:capture3, ->(*_args, **_kwargs) { ["", "", ok_status] }) do
      get "/cron"
      assert_equal 200, last_response.status
      body = last_response.body
      assert_includes body, 'badge badge-error">Preview Unavailable'
      assert_includes body, "Diff unavailable while the generated schedule preview cannot be read."
      assert_includes body, "Skipped job with invalid id"
      refute_includes body, 'badge badge-error">Status Unavailable'
      refute_includes body, "Diff unavailable while the scheduler status cannot be read."

      get "/cron?lang=tr"
      assert_equal 200, last_response.status
      assert_includes last_response.body, 'badge badge-error">Önizleme Okunamadı'
      assert_includes last_response.body, "Önerilen zamanlama önizlemesi okunamadığı için fark hesaplanamıyor."
    end
  end

  def test_cron_page_survives_corrupt_jobs_store
    ok_status = Struct.new(:success?).new(true)
    File.write(@config.jobs_file, "{not json\n")

    Open3.stub(:capture3, ->(*_args, **_kwargs) { ["", "", ok_status] }) do
      get "/cron"
      assert_equal 200, last_response.status
      body = last_response.body
      assert_includes body, 'badge badge-error">Preview Unavailable'
      assert_includes body, "Diff unavailable while the generated schedule preview cannot be read."
    end
  end

  def test_scheduler_install_state_handles_non_crontab_backends_and_unified_diff
    mac = AuditManager::Scheduler.new(@config, os: :macos)
    assert_equal :not_installed, mac.install_state(preview: mac.preview, current: { ok: true, content: "" })[:state]
    mac_state = mac.install_state(preview: mac.preview, current: { ok: true, content: "io.klim.cron-active\n" })
    assert_equal :installed_other, mac_state[:state]
    assert_nil mac_state[:diff]

    win = AuditManager::Scheduler.new(@config, os: :windows)
    assert_equal :not_installed, win.install_state(preview: win.preview, current: { ok: true, content: "" })[:state]
    assert_equal :installed_other, win.install_state(preview: win.preview, current: { ok: true, content: "TaskName: \\Klim\\klim-job-cron-active\n" })[:state]
    assert_equal :error, win.install_state(preview: win.preview, current: { ok: false, content: "" })[:state]

    assert_empty AuditManager::Scheduler.unified_diff("a\nb\n", "a\nb\n")
    diff = AuditManager::Scheduler.unified_diff("a\nb\nc\n", "a\nx\nc\n")
    assert_includes diff, "-b"
    assert_includes diff, "+x"
    assert_includes diff, " a"
    assert_includes diff, " c"
  end

  def test_chains_schedule_policy_labels_and_action_tooltips
    create_sample_job("chain-tooltip-job")
    AuditManager::ChainStore.new(@config).save(
      {
        "id" => "chain-tooltip", "name" => "Tooltip Chain", "steps" => ["chain-tooltip-job"],
        "cron_expr" => "0 3 * * *", "handoff_mode" => "strict", "stop_on_error" => true, "enabled" => true
      }, creating: true
    )

    get "/chains"
    assert_equal 200, last_response.status
    body = last_response.body
    assert_includes body, 'chain-meta-label">Schedule</span>'
    assert_includes body, 'chain-meta-label">Policy</span>'
    assert_includes body, 'role="note" tabindex="0" ' \
                          'title="Handoff mode: controls how step output is passed to the next step." ' \
                          'aria-label="Handoff mode: controls how step output is passed to the next step."'
    assert_includes body, 'title="Simulate steps without invoking the external agent (AUDIT_DRY_RUN=1)."'
    assert_includes body, 'title="Inspect recorded runs and step handoffs."'

    get "/chains?lang=tr"
    assert_equal 200, last_response.status
    tr_body = last_response.body
    assert_includes tr_body, 'chain-meta-label">Zamanlama</span>'
    assert_includes tr_body, 'chain-meta-label">Politika</span>'
    assert_includes tr_body, "Harici agent&#39;ı çalıştırmadan adımları simüle eder"
    assert_includes tr_body, "Kayıtlı koşumları ve adım handoff&#39;larını inceleyin."
  end

  def test_jobs_tab_filters_and_dashboard_overview_vs_list_views
    job_store = AuditManager::JobStore.new(@config)
    job_store.save(
      { "id" => "alpha-job", "name" => "Alpha Audit", "enabled" => true, "repo_dir" => @repo_dir,
        "source_type" => "prompt", "agent_type" => "claude", "audit_prompt" => "Check alpha", "timeout_sec" => 60 },
      creating: true
    )
    job_store.save(
      { "id" => "beta-job", "name" => "Beta Review", "enabled" => false, "repo_dir" => @repo_dir,
        "source_type" => "prompt", "agent_type" => "codex", "audit_prompt" => "Check beta", "timeout_sec" => 60 },
      creating: true
    )

    history = AuditManager::HistoryStore.new(@config)
    history.append(
      { "job_id" => "alpha-job", "job_name" => "Alpha Audit", "repo_dir" => @repo_dir,
        "agent_type" => "claude", "status" => "ok", "timestamp" => "2026-12-24T10:00:00Z", "duration_sec" => 45.0 }
    )
    history.append(
      { "job_id" => "beta-job", "job_name" => "Beta Review", "repo_dir" => @repo_dir,
        "agent_type" => "codex", "status" => "error", "timestamp" => "2026-12-24T11:00:00Z", "duration_sec" => 12.0 }
    )

    # Dashboard overview mode (default)
    get "/"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="view-switcher"'
    assert_includes last_response.body, "Repository Health"
    assert_includes last_response.body, "Agent Performance"
    assert_includes last_response.body, "Needs Attention"
    assert_includes last_response.body, "50.0%"

    # Dashboard list mode
    get "/?view=list"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'name="view" value="list"'
    refute_includes last_response.body, "Repository Health"

    # Dedicated Jobs tab with filters
    get "/jobs"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Alpha Audit"
    assert_includes last_response.body, "Beta Review"

    get "/jobs?status=enabled"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Alpha Audit"
    refute_includes last_response.body, "Beta Review"

    get "/jobs?agent=codex"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Beta Review"
    refute_includes last_response.body, "Alpha Audit"

    get "/jobs?q=alpha"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Alpha Audit"
    refute_includes last_response.body, "Beta Review"
  end

  def test_jobs_grouping_by_repo_and_chain
    repo_a = File.join(@tmp_dir, "repo-alpha")
    repo_b = File.join(@tmp_dir, "repo-beta")
    [repo_a, repo_b].each do |dir|
      FileUtils.mkdir_p(dir)
      system("git", "-C", dir, "init", "-q")
    end

    job_store = AuditManager::JobStore.new(@config)
    job_store.save(
      { "id" => "step-one", "name" => "Step One", "enabled" => true, "repo_dir" => repo_a,
        "agent_type" => "opencode", "source_type" => "prompt", "audit_prompt" => "Step 1",
        "cron_expr" => "0 1 * * *", "timeout_sec" => 600 },
      creating: true
    )
    job_store.save(
      { "id" => "step-two", "name" => "Step Two", "enabled" => false, "repo_dir" => repo_b,
        "agent_type" => "codex", "source_type" => "prompt", "audit_prompt" => "Step 2",
        "cron_expr" => "0 2 * * *", "timeout_sec" => 600 },
      creating: true
    )
    job_store.save(
      { "id" => "solo-job", "name" => "Solo Job", "enabled" => true, "repo_dir" => repo_a,
        "agent_type" => "agy", "source_type" => "prompt", "audit_prompt" => "Solo",
        "cron_expr" => "0 3 * * *", "timeout_sec" => 600 },
      creating: true
    )

    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save(
      { "id" => "nightly-pipe", "name" => "Nightly Pipeline", "enabled" => true,
        "steps" => %w[step-one step-two], "cron_expr" => "0 4 * * *" },
      creating: true
    )

    # Group by Repo
    get "/jobs?group=repo"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="panel job-group"'
    assert_includes last_response.body, 'data-job-groups-action="expand"'
    assert_includes last_response.body, 'data-job-groups-action="collapse"'
    assert_includes last_response.body, "repo-alpha"
    assert_includes last_response.body, "repo-beta"

    # Group by Chain (includes chain steps + standalone group)
    get "/jobs?group=chain"
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Nightly Pipeline"
    assert_includes last_response.body, "#1"
    assert_includes last_response.body, "#2"
    assert_includes last_response.body, "Standalone Jobs"
    assert_includes last_response.body, "Solo Job"

    # Chains view Group by Repo (multi-repo chain lands in Multi-Repo Chains)
    get "/chains?group=repo"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="panel job-group"'
    assert_includes last_response.body, "Multi-Repo Chains"
    assert_includes last_response.body, "Nightly Pipeline"

    # Reports view Group by Repo & Group by Job
    FileUtils.mkdir_p(@config.reports_dir)
    File.write(File.join(@config.reports_dir, "audit-step-one-20260401-010000.md"), "# Step One Report\n")
    File.write(File.join(@config.reports_dir, "audit-step-two-20260401-020000.md"), "# Step Two Report\n")

    get "/reports?group=repo"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="panel job-group"'
    assert_includes last_response.body, 'data-job-groups-action="expand"'
    assert_includes last_response.body, "repo-alpha"
    assert_includes last_response.body, "repo-beta"

    get "/reports?group=job"
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="panel job-group"'
    assert_includes last_response.body, "Step One"
    assert_includes last_response.body, "Step Two"
  end

  def test_dashboard_app_build_isolates_configs_without_mutating_env
    dir_a = File.join(@tmp_dir, "app-a-data")
    dir_b = File.join(@tmp_dir, "app-b-data")
    cfg_a = AuditManager::Config.new(data_dir: dir_a)
    cfg_b = AuditManager::Config.new(data_dir: dir_b)
    cfg_a.bootstrap!
    cfg_b.bootstrap!

    AuditManager::JobStore.new(cfg_a).save({
                                             "id" => "alpha-only-job",
                                             "name" => "Alpha Only Job",
                                             "repo_dir" => @repo_dir,
                                             "source_type" => "prompt",
                                             "audit_prompt" => "Inspect alpha",
                                             "timeout_sec" => 30
                                           }, creating: true)
    AuditManager::JobStore.new(cfg_b).save({
                                             "id" => "beta-only-job",
                                             "name" => "Beta Only Job",
                                             "repo_dir" => @repo_dir,
                                             "source_type" => "prompt",
                                             "audit_prompt" => "Inspect beta",
                                             "timeout_sec" => 30
                                           }, creating: true)

    before_data_dir = ENV["KLIM_DATA_DIR"]
    app_a = AuditManager::DashboardApp.build(config: cfg_a, environment: :test)
    app_b = AuditManager::DashboardApp.build(config: cfg_b, environment: :test)

    session_a = Rack::Test::Session.new(Rack::MockSession.new(app_a, "127.0.0.1"))
    session_b = Rack::Test::Session.new(Rack::MockSession.new(app_b, "127.0.0.1"))

    session_a.get "/jobs"
    assert_equal 200, session_a.last_response.status
    assert_includes session_a.last_response.body, "Alpha Only Job"
    refute_includes session_a.last_response.body, "Beta Only Job"

    session_b.get "/jobs"
    assert_equal 200, session_b.last_response.status
    assert_includes session_b.last_response.body, "Beta Only Job"
    refute_includes session_b.last_response.body, "Alpha Only Job"

    assert_equal before_data_dir, ENV["KLIM_DATA_DIR"]
  end

  def test_web_server_build_app_configures_host_port_and_validates_port
    app_default = AuditManager::Web::Server.build_app(config: @config, env: {})
    assert_operator app_default, :<, AuditManager::DashboardApp
    assert_equal "127.0.0.1", app_default.bind
    assert_equal 4567, app_default.port

    app_override = AuditManager::Web::Server.build_app(
      config: @config,
      env: { "KLIM_UI_HOST" => "0.0.0.0", "KLIM_UI_PORT" => "5000" },
      host: "127.0.0.1",
      port: "4999"
    )
    assert_equal "127.0.0.1", app_override.bind
    assert_equal 4999, app_override.port

    app_env = AuditManager::Web::Server.build_app(
      config: @config,
      env: { "AUDIT_UI_HOST" => "192.168.1.5", "AUDIT_UI_PORT" => "4568" }
    )
    assert_equal "192.168.1.5", app_env.bind
    assert_equal 4568, app_env.port

    assert_raises(AuditManager::ValidationError) do
      AuditManager::Web::Server.build_app(config: @config, env: {}, port: "0")
    end

    assert_raises(AuditManager::ValidationError) do
      AuditManager::Web::Server.build_app(config: @config, env: { "KLIM_UI_PORT" => "not-a-port" })
    end
  end

  def test_api_script_check_supports_optional_ext_param
    post "/api/script-check", { "content" => "#!/usr/bin/env bash\necho ok\n", "ext" => ".SH" }
    assert_equal 200, last_response.status
    assert_equal true, JSON.parse(last_response.body)["ok"]

    # Unknown ext falls back to config.default_script_ext (.sh on POSIX)
    post "/api/script-check", { "content" => "#!/usr/bin/env bash\nif [ 1 = 1 ]; then\n", "ext" => ".rb" }
    assert_equal 200, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]

    # PowerShell ext is accepted without raising (either checks via pwsh or skips)
    post "/api/script-check", { "content" => "Write-Output 'ok'\n", "ext" => ".ps1" }
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_includes [true, false], body["ok"]
  end

  def test_job_actions_preserve_jobs_return_path_when_referer_is_jobs
    create_sample_job("return-path-job")

    post "/jobs/return-path-job/toggle", {}, { "HTTP_REFERER" => "http://127.0.0.1/jobs?status=enabled" }
    assert_equal 302, last_response.status
    assert_match(%r{\Ahttp://127\.0\.0\.1/jobs\?notice=}, last_response.location)

    # Without /jobs referer, defaults to /
    post "/jobs/return-path-job/toggle", {}, { "HTTP_REFERER" => "http://127.0.0.1/" }
    assert_equal 302, last_response.status
    assert_match(%r{\Ahttp://127\.0\.0\.1/\?notice=}, last_response.location)

    # Delete with /jobs referer redirects back to /jobs
    post "/jobs/return-path-job/delete", {}, { "HTTP_REFERER" => "http://127.0.0.1/jobs" }
    assert_equal 302, last_response.status
    assert_match(%r{\Ahttp://127\.0\.0\.1/jobs\?notice=}, last_response.location)
  end

  def test_api_jobs_bulk_create_rejects_batches_above_cap_without_writes
    limit = AuditManager::Web::Routes::API::MAX_BULK_CREATE_JOBS
    assert_equal AuditManager::Web::Routes::Dashboard::MAX_BULK_DELETE_FILES, limit

    jobs = Array.new(limit + 1) do |idx|
      {
        "id" => "bulk-job-#{idx}", "name" => "Bulk Job #{idx}", "repo_dir" => @repo_dir,
        "source_type" => "prompt", "audit_prompt" => "Check the repository."
      }
    end
    post "/api/jobs", JSON.generate({ "jobs" => jobs }), "CONTENT_TYPE" => "application/json"
    assert_equal 413, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal false, body["ok"]
    assert_includes body["error"], limit.to_s
    assert_empty AuditManager::JobStore.new(@config).all

    # A batch within the cap still succeeds.
    post "/api/jobs", JSON.generate({ "jobs" => jobs.first(2) }), "CONTENT_TYPE" => "application/json"
    assert_equal 201, last_response.status
    assert_equal 2, JSON.parse(last_response.body)["created"].size
  end

  def test_api_jobs_bulk_create_validates_all_items_before_writing_any
    valid = {
      "id" => "bulk-valid-first", "name" => "Valid First", "repo_dir" => @repo_dir,
      "source_type" => "prompt", "audit_prompt" => "Check the repository."
    }
    invalid = {
      "id" => "bulk-invalid-inline", "name" => "Invalid Inline", "repo_dir" => @repo_dir,
      "source_type" => "inline", "inline_script" => "   "
    }
    valid_last = valid.merge("id" => "bulk-valid-last", "name" => "Valid Last")
    case_clash = valid.merge("id" => "BULK-VALID-FIRST", "name" => "Case Clash")

    post "/api/jobs", JSON.generate({ "jobs" => [valid, invalid, valid_last, case_clash] }), "CONTENT_TYPE" => "application/json"
    assert_equal 422, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal false, body["ok"]
    assert_empty body["created"]
    assert_equal 2, body["errors"].size
    assert_includes body["errors"].first, "script content is empty"
    assert_includes body["errors"].last, "case-insensitive filesystems"
    assert_empty AuditManager::JobStore.new(@config).all
  end

  def test_analytics_helpers_share_entry_templates_and_success_rate
    harness = Object.new
    harness.extend(AuditManager::Web::Helpers::AnalyticsHelpers)
    config = @config
    harness.define_singleton_method(:config) { config }

    assert_equal(
      {
        "repo_dir" => "/tmp/repo", "label" => "repo", "jobs_count" => 0, "enabled_count" => 0,
        "runs_count" => 0, "ok_count" => 0, "last_status" => nil, "last_run_at" => nil
      },
      harness.new_repo_entry("/tmp/repo")
    )
    assert_equal(
      {
        "agent" => "agy", "jobs_count" => 0, "runs_count" => 0, "ok_count" => 0,
        "duration_sum" => 0.0, "duration_count" => 0
      },
      harness.new_agent_entry("agy")
    )
    assert_nil harness.success_rate(0, 0)
    assert_equal 50, harness.success_rate(1, 2)
    assert_equal 67, harness.success_rate(2, 3)
    assert_equal 100, harness.success_rate(3, 3)

    jobs = [
      { "id" => "j1", "repo_dir" => "/tmp/alpha", "enabled" => true, "agent_type" => "agy" },
      { "id" => "j2", "repo_dir" => "/tmp/alpha", "enabled" => false, "agent_type" => "claude" },
      { "id" => "j3", "repo_dir" => "/tmp/beta", "enabled" => true },
      { "id" => "j4", "repo_dir" => "", "agent_type" => "agy" }
    ]
    runs = [
      { "repo_dir" => "/tmp/alpha", "agent_type" => "agy", "status" => "ok", "timestamp" => "t1", "duration_sec" => 10.0 },
      { "repo_dir" => "/tmp/alpha", "agent_type" => "agy", "status" => "error", "timestamp" => "t2", "duration_sec" => 20.0 },
      { "repo_dir" => "/tmp/beta", "agent_type" => "claude", "status" => "ok", "timestamp" => "t3", "duration_sec" => 5.0 },
      { "repo_dir" => "", "agent_type" => "", "status" => "ok", "timestamp" => "t4" }
    ]

    assert_equal(
      [
        { "repo_dir" => "/tmp/alpha", "label" => "alpha", "jobs_count" => 2, "enabled_count" => 1,
          "runs_count" => 2, "ok_count" => 1, "last_status" => "ok", "last_run_at" => "t1", "success_rate" => 50 },
        { "repo_dir" => "/tmp/beta", "label" => "beta", "jobs_count" => 1, "enabled_count" => 1,
          "runs_count" => 1, "ok_count" => 1, "last_status" => "ok", "last_run_at" => "t3", "success_rate" => 100 }
      ],
      harness.build_repo_health(jobs, runs)
    )
    assert_equal(
      [
        { "agent" => "agy", "jobs_count" => 3, "runs_count" => 2, "ok_count" => 1,
          "duration_sum" => 30.0, "duration_count" => 2, "success_rate" => 50, "avg_duration_sec" => 15.0 },
        { "agent" => "claude", "jobs_count" => 1, "runs_count" => 1, "ok_count" => 1,
          "duration_sum" => 5.0, "duration_count" => 1, "success_rate" => 100, "avg_duration_sec" => 5.0 }
      ],
      harness.build_agent_breakdown(jobs, runs)
    )
  end
end

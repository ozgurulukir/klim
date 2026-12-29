# frozen_string_literal: true

require_relative "test_helper"

class CliTest < AuditManagerTestCase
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

  def test_doctor_command_and_bootstrap_prompt_defaults
    @config.bootstrap!
    assert_empty AuditManager::JobStore.new(@config).all
    assert_empty AuditManager::PromptStore.new(@config).all

    code, out, err = run_cli(["doctor", "--json"])
    assert_equal 0, code, err
    doc = JSON.parse(out)
    assert_equal AuditManager::VERSION, doc["version"]
    assert_equal %w[data_dir data_dir_writable git_path host_os installed_agents platform ruby_version
                    scheduler_available scheduler_backend scheduler_bin update version],
                 doc.keys.sort, "doctor --json keys must stay stable for scripts"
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

  def test_cli_history_passes_limit_when_unfiltered_and_filters_before_limit
    store = AuditManager::HistoryStore.new(@config)
    store.append({ "job_id" => "target", "status" => "ok", "timestamp" => "t1" })
    store.append({ "job_id" => "other", "status" => "ok", "timestamp" => "t2" })
    store.append({ "job_id" => "other", "status" => "error", "timestamp" => "t3" })

    seen_limits = []
    seen_filtered = []
    original_all = store.method(:all)
    original_filtered = store.method(:filtered_page)
    spy_all = lambda do |limit: nil|
      seen_limits << limit
      original_all.call(limit: limit)
    end
    spy_filtered = lambda do |limit:, offset: 0, job_id: nil, status: nil|
      seen_filtered << { limit: limit, offset: offset, job_id: job_id, status: status }
      original_filtered.call(limit: limit, offset: offset, job_id: job_id, status: status)
    end

    store.stub(:all, spy_all) do
      store.stub(:filtered_page, spy_filtered) do
        AuditManager::HistoryStore.stub(:new, ->(_cfg) { store }) do
          code, out, _err = run_cli(["history", "--limit", "2", "--json"])
          assert_equal 0, code
          assert_equal 2, JSON.parse(out).size
          assert_equal [2], seen_limits
          assert_empty seen_filtered

          seen_limits.clear
          code, out, _err = run_cli(["history", "--job", "target", "--limit", "1", "--json"])
          assert_equal 0, code
          assert_equal(["target"], JSON.parse(out).map { |r| r["job_id"] })
          assert_empty seen_limits
          assert_equal [{ limit: 1, offset: 0, job_id: "target", status: nil }], seen_filtered
        end
      end
    end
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

    # The `chain` alias emits the same passive notice as `chains`.
    ["chains", "chain"].each do |command|
      tty_err_alias = StringIO.new
      tty_err_alias.define_singleton_method(:tty?) { true }
      out_alias = StringIO.new
      code_alias = AuditManager::CLI.new(
        [command, "list"], config: @config, stdout: out_alias, stderr: tty_err_alias, update_checker: checker
      ).run
      assert_equal 0, code_alias, tty_err_alias.string
      assert_includes tty_err_alias.string, "Update available:", "#{command} must show the passive notice"
    end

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

  def test_cli_cron_status_survives_invalid_utf8_content
    # sanitize_stream previously called String#split on raw bytes and raised
    # ArgumentError, caught generically by the CLI top-level rescue.
    bad = "# comment \xFF\xFE\nkeep: 1\n".dup.force_encoding(Encoding::UTF_8)
    fake_scheduler = Object.new
    fake_scheduler.define_singleton_method(:status) { { ok: true, content: bad } }

    AuditManager::Scheduler.stub(:new, fake_scheduler) do
      code, out, err = run_cli(["cron", "status"])
      assert_equal 0, code, err
      assert_empty err
      assert_includes out, "\uFFFD"
      assert_includes out, "keep: 1"
    end
  end

  def test_cli_cron_status_reports_actionable_invalid_utf8_crontab_error
    bad_stdout = "# comment \xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)
    ok_status = Struct.new(:success?).new(true)
    Open3.stub(:capture3, ->(*_args, **_kwargs) { [bad_stdout, "", ok_status] }) do
      code, out, err = run_cli(["cron", "status"])
      assert_equal 1, code
      assert_empty out
      assert_includes err, "invalid UTF-8"
      assert_includes err, "To fix"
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

  def test_cli_meta_commands_do_not_create_data_dir
    fresh_data_dir = File.join(@tmp_dir, "uninitialized-klim-data")
    fresh_config = AuditManager::Config.new(data_dir: fresh_data_dir)

    [["--help"], ["version"], ["completion", "bash"]].each do |argv|
      out = StringIO.new
      err = StringIO.new
      code = AuditManager::CLI.new(argv, config: fresh_config, stdout: out, stderr: err).run
      assert_equal 0, code, err.string
      refute_path_exists fresh_data_dir, "expected `klim #{argv.join(" ")}` not to create data_dir"
    end
  end

  def test_cli_history_filters_with_streamed_filtered_page
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "job-a", "status" => "ok", "timestamp" => "2026-12-25T10:00:00Z" })
    history.append({ "job_id" => "job-b", "status" => "error", "timestamp" => "2026-12-25T10:01:00Z" })
    history.append({ "job_id" => "job-a", "status" => "error", "timestamp" => "2026-12-25T10:02:00Z" })
    history.append({ "job_id" => "job-a", "status" => "ok", "timestamp" => "2026-12-25T10:03:00Z" })
    history.append({ "job_id" => "job-a", "status" => "ok", "timestamp" => "2026-12-25T10:04:00Z" })

    code, out, err = run_cli(["history", "--job", "job-a", "--status", "ok", "--limit", "2", "--json"])
    assert_equal 0, code, err
    records = JSON.parse(out)
    assert_equal(%w[2026-12-25T10:04:00Z 2026-12-25T10:03:00Z], records.map { |r| r["timestamp"] })
  end

  def test_cli_jobs_update_changes_only_passed_fields
    create_sample_job("update-job")
    before = AuditManager::JobStore.new(@config).find("update-job")

    code, out, err = run_cli(["jobs", "update", "update-job", "--prompt", "Updated prompt text", "--json"])
    assert_equal 0, code, err
    updated = JSON.parse(out)
    assert_equal "Updated prompt text", updated["audit_prompt"]
    assert_equal before.except("audit_prompt"), updated.except("audit_prompt")

    code, out, err = run_cli(["jobs", "update", "update-job", "--name", "Renamed Job"])
    assert_equal 0, code, err
    assert_includes out, "Updated job 'update-job'"
    assert_equal "Renamed Job", AuditManager::JobStore.new(@config).find("update-job")["name"]
  end

  def test_cli_update_without_change_flag_and_unknown_ids_exit_two
    create_sample_job("update-job")
    AuditManager::PromptStore.new(@config).save({ "id" => "update-prompt", "title" => "T", "content" => "C" })
    AuditManager::ChainStore.new(@config).save({ "id" => "update-chain", "name" => "C", "steps" => ["update-job"] })

    [%w[jobs update update-job], %w[chains update update-chain], %w[prompts update update-prompt]].each do |argv|
      code, _out, err = run_cli(argv)
      assert_equal 2, code, argv.inspect
      assert_includes err, "no change was given"
    end

    [%w[jobs update missing --prompt x], %w[chains update missing --description x], %w[prompts update missing --title x]].each do |argv|
      code, _out, err = run_cli(argv)
      assert_equal 2, code, argv.inspect
      assert_includes err, "not found"
      refute_includes err, "Traceback"
    end
  end

  def test_cli_jobs_update_validates_args_workspace_consent_and_dry_run
    create_sample_job("update-job")
    store = AuditManager::JobStore.new(@config)

    code, _out, err = run_cli(["jobs", "update", "update-job", "--args", "--yolo"])
    assert_equal 2, code, err
    assert_includes err, "sandbox/approval override flag '--yolo'"
    assert_equal "", store.find("update-job")["agent_args"]

    code, _out, err = run_cli(["jobs", "update", "update-job", "--workspace", "worktree_write"])
    assert_equal 2, code, err
    assert_includes err, "--confirm-workspace-mode"
    assert_equal "read_only", store.find("update-job")["workspace_mode"]

    code, out, err = run_cli(["jobs", "update", "update-job", "--workspace", "worktree_write", "--confirm-workspace-mode", "--dry-run", "--json"])
    assert_equal 0, code, err
    assert_equal "worktree_write", JSON.parse(out)["workspace_mode"]
    assert_equal "read_only", store.find("update-job")["workspace_mode"], "dry-run must not write"

    code, _out, err = run_cli(["jobs", "update", "update-job", "--workspace", "worktree_write", "--confirm-workspace-mode"])
    assert_equal 0, code, err
    assert_equal "worktree_write", store.find("update-job")["workspace_mode"]
  end

  def test_cli_jobs_create_and_update_base_ref
    store = AuditManager::JobStore.new(@config)

    code, out, err = run_cli(["jobs", "create", "--id", "base-ref-cli", "--name", "Base Ref CLI",
                              "--repo", @repo_dir, "--prompt", "hi", "--base-ref", "origin/main", "--json"])
    assert_equal 0, code, err
    assert_equal "origin/main", JSON.parse(out)["base_ref"]

    code, out, err = run_cli(["jobs", "update", "base-ref-cli", "--base-ref", "origin/develop", "--json"])
    assert_equal 0, code, err
    assert_equal "origin/develop", JSON.parse(out)["base_ref"]

    # Empty string clears back to HEAD semantics.
    code, _out, err = run_cli(["jobs", "update", "base-ref-cli", "--base-ref", ""])
    assert_equal 0, code, err
    assert_equal "", store.find("base-ref-cli")["base_ref"]

    code, _out, err = run_cli(["jobs", "update", "base-ref-cli", "--base-ref", "main@{1}"])
    assert_equal 2, code, err
    assert_includes err, "base_ref"
    assert_equal "", store.find("base-ref-cli")["base_ref"]

    # --base-ref owns its following token, so a global --lang=tr value cannot
    # be stolen from it (which used to produce "missing argument: --base-ref").
    code, _out, err = run_cli(["jobs", "create", "--id", "base-ref-lang", "--name", "Base Ref Lang",
                               "--repo", @repo_dir, "--prompt", "hi", "--base-ref", "--lang=tr", "--json"])
    assert_equal 2, code, err
    refute_includes err, "missing argument: --base-ref"
    assert_includes err, "base_ref"
    assert_equal "en", AuditManager::I18n.locale

    code, out, err = run_cli(["jobs", "create", "--id", "base-ref-lang-ok", "--name", "Base Ref Lang OK",
                              "--repo", @repo_dir, "--prompt", "hi", "--base-ref", "origin/main", "--lang=tr", "--json"])
    assert_equal 0, code, err
    assert_equal "origin/main", JSON.parse(out)["base_ref"]
    assert_equal "tr", AuditManager::I18n.locale
  end

  def test_cli_history_accepts_interrupted_status
    code, out, err = run_cli(["history", "--status", "interrupted", "--json"])
    assert_equal 0, code, err
    assert_equal [], JSON.parse(out)
  end

  def test_cli_jobs_create_rejects_forbidden_and_malformed_agent_args
    base = ["jobs", "create", "--id", "args-job", "--name", "Args Job", "--repo", @repo_dir, "--prompt", "Check"]
    [
      ["-C /tmp/evil", "Cannot use directory override flag"],
      ["--dir /tmp/evil", "Cannot use directory override flag"],
      ["--yolo", "Cannot use sandbox/approval override flag"],
      ["--dangerously-skip-permissions", "Cannot use sandbox/approval override flag"],
      ["--", "Cannot use '--' in agent_args"],
      ["--model 'unterminated", "Invalid agent_args syntax"]
    ].each do |args, expected|
      code, out, err = run_cli(base + ["--args=#{args}"])
      assert_equal 2, code, "#{args.inspect}: #{err}"
      assert_empty out
      assert_includes err, expected
    end

    assert_empty AuditManager::JobStore.new(@config).all

    code, _out, err = run_cli(base + ["--args=--model gpt-5"])
    assert_equal 0, code, err
    assert_equal "--model gpt-5", AuditManager::JobStore.new(@config).find("args-job")["agent_args"]
  end

  def test_cli_status_reports_interrupted_runs
    AuditManager::HistoryStore.new(@config).append({ "job_id" => "cli-job", "status" => "interrupted", "timestamp" => "2026-12-28T10:00:00Z" })

    code, out, err = run_cli(["status", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)["summary"]
    assert_equal 1, summary["total"]
    assert_equal 1, summary["interrupted"]

    code, out, err = run_cli(["status"])
    assert_equal 0, code, err
    assert_includes out, "interrupted=1"
  end

  def test_cli_gc_table_driven_output_preserves_every_summary_line
    summary = {
      "removed" => [{ "name" => "wt-a", "job_id" => "job-a" }],
      "failed" => [{ "name" => "wt-b", "job_id" => "job-b" }],
      "failed_no_hooks" => ["hooks-fail"],
      "removed_manifests" => ["manifest-a"],
      "removed_incomplete_runs" => ["run-a"],
      "removed_no_hooks" => ["hooks-a"],
      "skipped_active" => [{ "name" => "wt-active", "job_id" => "job-active" }],
      "skipped_active_no_hooks" => ["hooks-active"],
      "skipped_unknown" => ["wt-unknown"],
      "skipped_unsafe" => ["wt-unsafe"],
      "skipped_unsafe_no_hooks" => ["hooks-unsafe"]
    }
    gc_stub = Object.new
    gc_stub.define_singleton_method(:run) { |**_opts| summary }

    [false, true].each do |dry_run|
      args = dry_run ? ["gc", "--dry-run"] : ["gc"]
      out = StringIO.new
      err = StringIO.new
      cli = AuditManager::CLI.new(args, config: @config, stdout: out, stderr: err)
      code = AuditManager::WorktreeGC.stub(:new, gc_stub) { cli.run }
      assert_equal 1, code, err.string

      label = dry_run ? "Would remove" : "Removed"
      suffix = dry_run ? " (dry-run)" : ""
      lines = out.string.lines.map(&:chomp)
      assert_equal [
        "#{label} stale worktree wt-a (job job-a)",
        "Failed to remove stale worktree wt-b (job job-b)",
        "Failed to remove orphan hooks dir hooks-fail",
        "#{label} orphan manifest manifest-a",
        "#{label} incomplete chain run run-a",
        "#{label} orphan hooks dir hooks-a",
        "Skipped active worktree wt-active (job job-active)",
        "Skipped active or recent hooks dir hooks-active",
        "Skipped worktree with no metadata wt-unknown",
        "Skipped unsafe worktree path wt-unsafe",
        "Skipped unsafe hooks path hooks-unsafe",
        "GC complete: removed=1 skipped_active=1 skipped_unknown=1 skipped_unsafe=1 skipped_unsafe_no_hooks=1 failed=1 failed_no_hooks=1#{suffix}"
      ], lines
    end
  end

  def test_cli_jobs_update_running_job_lock_fails_cleanly_without_writing
    create_sample_job("update-job")
    jobs_file = @config.jobs_file
    before = File.read(jobs_file)

    lock_path = File.join(@config.job_locks_dir, "update-job.lock")
    File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock_file|
      lock_file.flock(File::LOCK_EX)
      code, out, err = run_cli(["jobs", "update", "update-job", "--prompt", "Should not save"])
      assert_equal 2, code, err
      assert_empty out
      assert_includes err, "currently running"
      assert_equal 1, err.lines.size, "locked update must be one clean line, no backtrace: #{err.inspect}"
    end
    assert_equal before, File.read(jobs_file)
  end

  def test_cli_jobs_update_prompt_id_and_mutual_exclusion
    create_sample_job("update-job")
    AuditManager::PromptStore.new(@config).save({ "id" => "saved-prompt", "title" => "Saved", "content" => "Saved body" })

    code, _out, err = run_cli(["jobs", "update", "update-job", "--prompt", "x", "--prompt-id", "saved-prompt"])
    assert_equal 2, code, err
    assert_includes err, "both define the job prompt"

    code, _out, err = run_cli(["jobs", "update", "update-job", "--prompt-id", "missing-prompt"])
    assert_equal 2, code, err
    assert_includes err, "Prompt 'missing-prompt' not found"

    code, out, err = run_cli(["jobs", "update", "update-job", "--prompt-id", "saved-prompt", "--json"])
    assert_equal 0, code, err
    assert_equal "Saved body\n", JSON.parse(out)["audit_prompt"]
  end

  def test_cli_jobs_update_source_transitions_and_inline_file
    store = AuditManager::JobStore.new(@config)
    store.save({
                 "id" => "inline-job", "name" => "Inline", "enabled" => true, "repo_dir" => @repo_dir,
                 "source_type" => "inline", "agent_type" => "agy", "timeout_sec" => 60
               }, inline_script: "#!/usr/bin/env bash\necho one\n", creating: true)
    script_path = store.script_path_for("inline-job")
    assert_equal "#!/usr/bin/env bash\necho one\n", File.read(script_path)

    # Unrelated edit keeps the stored inline script body.
    code, _out, err = run_cli(["jobs", "update", "inline-job", "--name", "Inline Renamed"])
    assert_equal 0, code, err
    assert_equal "#!/usr/bin/env bash\necho one\n", File.read(script_path)

    # --inline-file replaces the body and implies --source inline.
    replacement = File.join(@tmp_dir, "replacement.sh")
    File.write(replacement, "#!/usr/bin/env bash\necho two\n")
    code, _out, err = run_cli(["jobs", "update", "inline-job", "--inline-file", replacement])
    assert_equal 0, code, err
    assert_equal "#!/usr/bin/env bash\necho two\n", File.read(script_path)

    # --inline-file with an explicit non-inline source is rejected pre-write.
    code, _out, err = run_cli(["jobs", "update", "inline-job", "--inline-file", replacement, "--source", "file"])
    assert_equal 2, code, err
    assert_includes err, "--inline-file requires --source inline"
    assert_equal "#!/usr/bin/env bash\necho two\n", File.read(script_path)

    # An empty inline body fails validation and leaves the record intact.
    empty = File.join(@tmp_dir, "empty.sh")
    File.write(empty, "")
    code, _out, err = run_cli(["jobs", "update", "inline-job", "--inline-file", empty])
    assert_equal 2, code, err
    assert_equal "#!/usr/bin/env bash\necho two\n", File.read(script_path)
    assert_equal "Inline Renamed", store.find("inline-job")["name"]

    # Leaving inline removes the stored script.
    code, _out, err = run_cli(["jobs", "update", "inline-job", "--source", "prompt", "--prompt", "Now a prompt job"])
    assert_equal 0, code, err
    assert_equal "prompt", store.find("inline-job")["source_type"]
    refute_path_exists script_path

    # --script implies --source file.
    shared = File.join(@tmp_dir, "shared.sh")
    File.write(shared, "#!/usr/bin/env bash\necho shared\n")
    code, _out, err = run_cli(["jobs", "update", "inline-job", "--script", shared])
    assert_equal 0, code, err
    updated = store.find("inline-job")
    assert_equal "file", updated["source_type"]
    assert_equal File.expand_path(shared), updated["script_path"]
  end

  def test_cli_chains_and_prompts_update_leave_history_and_runs_untouched
    create_sample_job("update-job")
    create_sample_job("update-job-2")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "update-chain", "name" => "Chain", "steps" => ["update-job"], "description" => "old" })
    manifest_path = File.join(@config.chains_dir, "update-chain", "runs", "run-1", "manifest.json")
    FileUtils.mkdir_p(File.dirname(manifest_path))
    File.write(manifest_path, "{\"sentinel\":true}\n")

    code, out, err = run_cli(["chains", "update", "update-chain", "--description", "new desc", "--dry-run", "--json"])
    assert_equal 0, code, err
    assert_equal "new desc", JSON.parse(out)["description"]
    assert_equal "old", chain_store.find("update-chain")["description"], "dry-run must not write"

    code, out, err = run_cli(["chains", "update", "update-chain", "--description", "new desc", "--steps", "update-job,update-job-2", "--cron", "30 4 * * *", "--json"])
    assert_equal 0, code, err
    updated_chain = JSON.parse(out)
    assert_equal "new desc", updated_chain["description"]
    assert_equal %w[update-job update-job-2], updated_chain["steps"]
    assert_equal "30 4 * * *", updated_chain["cron_expr"]
    assert_equal "{\"sentinel\":true}\n", File.read(manifest_path), "chain update must not touch run manifests"

    prompt_store = AuditManager::PromptStore.new(@config)
    prompt_store.save({ "id" => "update-prompt", "title" => "Old", "content" => "Old body", "description" => "keep" })
    code, out, err = run_cli(["prompts", "update", "update-prompt", "--title", "New", "--content", "New body", "--json"])
    assert_equal 0, code, err
    updated_prompt = JSON.parse(out)
    assert_equal "New", updated_prompt["title"]
    assert_equal "New body\n", updated_prompt["content"]
    assert_equal "keep", updated_prompt["description"]
  end

  def test_cli_update_dry_run_validates_merged_record_before_printing
    create_sample_job("update-job")
    job_store = AuditManager::JobStore.new(@config)
    prompt_store = AuditManager::PromptStore.new(@config)
    prompt_store.save({ "id" => "update-prompt", "title" => "Old", "content" => "Old body" })
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "update-chain", "name" => "Chain", "steps" => ["update-job"] })

    # Invalid merged records must fail dry-run exactly like a real save,
    # before anything is printed or written.
    code, out, err = run_cli(["jobs", "update", "update-job", "--cron", "bogus-cron", "--dry-run", "--json"])
    assert_equal 2, code, err
    assert_empty out
    assert_includes err, "cron_expr must have exactly five fields"
    assert_equal "0 2 * * *", job_store.find("update-job")["cron_expr"]

    code, out, err = run_cli(["chains", "update", "update-chain", "--handoff", "bogus", "--dry-run", "--json"])
    assert_equal 2, code, err
    assert_empty out
    assert_includes err, "handoff_mode 'bogus' is invalid"

    code, out, err = run_cli(["chains", "update", "update-chain", "--cron", "bogus", "--dry-run", "--json"])
    assert_equal 2, code, err
    assert_empty out
    assert_includes err, "cron_expr must have exactly five fields"
    assert_equal "", chain_store.find("update-chain")["cron_expr"]

    code, out, err = run_cli(["prompts", "update", "update-prompt", "--title", "", "--dry-run", "--json"])
    assert_equal 2, code, err
    assert_empty out
    assert_includes err, "title is empty"
    assert_equal "Old", prompt_store.find("update-prompt")["title"]

    # Valid dry-runs still succeed, print the raw merged record, and write nothing.
    code, out, err = run_cli(["jobs", "update", "update-job", "--cron", "15 3 * * *", "--dry-run", "--json"])
    assert_equal 0, code, err
    assert_equal "15 3 * * *", JSON.parse(out)["cron_expr"]
    assert_equal "0 2 * * *", job_store.find("update-job")["cron_expr"], "dry-run must not write"

    code, out, err = run_cli(["chains", "update", "update-chain", "--handoff", "strict", "--dry-run", "--json"])
    assert_equal 0, code, err
    assert_equal "strict", JSON.parse(out)["handoff_mode"]
    assert_equal "best_effort", chain_store.find("update-chain")["handoff_mode"], "dry-run must not write"

    code, out, err = run_cli(["prompts", "update", "update-prompt", "--title", "New Title", "--dry-run", "--json"])
    assert_equal 0, code, err
    assert_equal "New Title", JSON.parse(out)["title"]
    assert_equal "Old", prompt_store.find("update-prompt")["title"], "dry-run must not write"

    # An inline job that keeps its source validates against its stored
    # script body, matching the real save path.
    job_store.save({
                     "id" => "inline-job", "name" => "Inline", "enabled" => true, "repo_dir" => @repo_dir,
                     "source_type" => "inline", "agent_type" => "agy", "timeout_sec" => 60
                   }, inline_script: "#!/usr/bin/env bash\necho one\n", creating: true)
    code, out, err = run_cli(["jobs", "update", "inline-job", "--name", "Inline Renamed", "--dry-run", "--json"])
    assert_equal 0, code, err
    assert_equal "Inline Renamed", JSON.parse(out)["name"]
    assert_equal "Inline", job_store.find("inline-job")["name"], "dry-run must not write"

    empty = File.join(@tmp_dir, "empty.sh")
    File.write(empty, "")
    code, out, err = run_cli(["jobs", "update", "inline-job", "--inline-file", empty, "--dry-run", "--json"])
    assert_equal 2, code, err
    assert_empty out
    assert_includes err, "script content is empty"
  end

  def test_cli_run_and_chains_run_fetch_and_require_clean_flags
    seen = nil
    fake_runner = Object.new
    fake_runner.define_singleton_method(:run_all) do
      seen = [ENV["KLIM_FETCH_BEFORE_RUN"], ENV["KLIM_REQUIRE_CLEAN_REPO"], ENV["AUDIT_DRY_RUN"]]
      []
    end
    run_argv = ["run", "--fetch", "--require-clean", "--dry-run", "--json"]
    cli = AuditManager::CLI.new(run_argv, config: @config, stdout: StringIO.new, stderr: StringIO.new)
    assert_equal 0, cli.stub(:runner, fake_runner) { cli.run }
    assert_equal ["1", "1", "1"], seen
    assert_nil ENV["KLIM_FETCH_BEFORE_RUN"]
    assert_nil ENV["KLIM_REQUIRE_CLEAN_REPO"]
    assert_nil ENV["AUDIT_DRY_RUN"]

    seen = nil
    default_cli = AuditManager::CLI.new(["run", "--dry-run"], config: @config, stdout: StringIO.new, stderr: StringIO.new)
    assert_equal 0, default_cli.stub(:runner, fake_runner) { default_cli.run }
    assert_equal [nil, nil, "1"], seen

    seen_chain = nil
    fake_chain_runner = Object.new
    fake_chain_runner.define_singleton_method(:run_chain) do |chain_id, exclusive: false, cleanup: nil|
      seen_chain = [chain_id, ENV["KLIM_FETCH_BEFORE_RUN"], ENV["KLIM_REQUIRE_CLEAN_REPO"], ENV["AUDIT_DRY_RUN"], cleanup, exclusive]
      { "chain_id" => chain_id, "status" => "ok", "steps" => [] }
    end
    chain_cli = AuditManager::CLI.new(["chains", "run", "c1", "--fetch", "--require-clean", "--dry-run", "--exclusive", "--json"],
                                      config: @config, stdout: StringIO.new, stderr: StringIO.new)
    assert_equal 0, chain_cli.stub(:chain_runner, fake_chain_runner) { chain_cli.run }
    assert_equal ["c1", "1", "1", "1", nil, true], seen_chain
    assert_nil ENV["KLIM_FETCH_BEFORE_RUN"]
    assert_nil ENV["KLIM_REQUIRE_CLEAN_REPO"]
    assert_nil ENV["AUDIT_DRY_RUN"]

    code, out, err = run_cli(["run", "--bogus"])
    assert_equal 2, code
    assert_includes err, "invalid option"
    assert_empty out
  end

  def test_cli_chains_create_update_show_preamble_suffix_and_max_duration
    create_sample_job("flag-job")
    preamble_file = File.join(@tmp_dir, "preamble.md")
    suffix_file = File.join(@tmp_dir, "suffix.md")
    File.write(preamble_file, "PREAMBLE {{chain_id}}\n")
    File.write(suffix_file, "SUFFIX {{step_index}}\n")

    code, out, err = run_cli(["chains", "create", "--id", "flag-chain", "--name", "Flag Chain",
                              "--steps", "flag-job", "--max-duration", "900",
                              "--preamble-file", preamble_file, "--suffix-file", suffix_file, "--json"])
    assert_equal 0, code, err
    chain = JSON.parse(out)
    assert_equal "PREAMBLE {{chain_id}}\n", chain["prompt_preamble"]
    assert_equal "SUFFIX {{step_index}}\n", chain["prompt_suffix"]
    assert_equal 900, chain["max_duration_sec"]

    code, out, err = run_cli(["chains", "show", "flag-chain"])
    assert_equal 0, code, err
    assert_includes out, "Max Duration:  900s"
    assert_includes out, "Prompt Preamble: #{chain["prompt_preamble"].bytesize} bytes"
    assert_includes out, "Prompt Suffix:   #{chain["prompt_suffix"].bytesize} bytes"

    code, out, err = run_cli(["chains", "update", "flag-chain", "--max-duration", "0", "--dry-run"])
    assert_equal 0, code, err
    assert_includes out, "Max Duration:  (unlimited)"

    code, _out, err = run_cli(["chains", "create", "--id", "bad-file-chain", "--name", "Bad",
                               "--steps", "flag-job", "--preamble-file", File.join(@tmp_dir, "missing.md")])
    assert_equal 2, code
    assert_includes err, "Cannot read --preamble-file"

    oversized = File.join(@tmp_dir, "huge.md")
    File.write(oversized, "x" * (AuditManager::ChainStore::MAX_PROMPT_BLOCK_BYTES + 1))
    code, _out, err = run_cli(["chains", "update", "flag-chain", "--suffix-file", oversized])
    assert_equal 2, code
    assert_includes err, "exceeds #{AuditManager::ChainStore::MAX_PROMPT_BLOCK_BYTES} bytes"

    invalid_utf8 = File.join(@tmp_dir, "bad.md")
    File.binwrite(invalid_utf8, "\xFF\xFE".b)
    code, _out, err = run_cli(["chains", "update", "flag-chain", "--preamble-file", invalid_utf8])
    assert_equal 2, code
    assert_includes err, "not valid UTF-8"
  end

  def test_cli_chains_run_cleanup_modes_and_default_hint
    create_sample_job("cleanup-cli-job")
    AuditManager::ChainStore.new(@config).save(
      { "id" => "cleanup-cli-chain", "name" => "Cleanup", "steps" => ["cleanup-cli-job"] }, creating: true
    )
    seen = []
    fake_chain_runner = Object.new
    fake_chain_runner.define_singleton_method(:run_chain) do |chain_id, cleanup: nil, **_opts|
      seen << cleanup
      {
        "chain_id" => chain_id, "status" => "ok", "stop_reason" => nil, "duration_sec" => 0.1,
        "cleanup" => cleanup, "cleaned_worktrees" => [], "cleaned_branches" => [], "cleanup_errors" => [],
        "steps" => [
          { "step_index" => 1, "job_id" => "cleanup-cli-job", "status" => "ok", "duration_sec" => 0.1,
            "handoff_valid" => false, "handoff_error" => nil, "report_file" => "r.md",
            "worktree_dir" => "/data/worktrees/abc123",
            "worktree_branch" => "klim/cleanup-cli-job/20261229-120000-abcd" }
        ]
      }
    end

    run_cleanup_cli = lambda do |argv|
      out = StringIO.new
      err = StringIO.new
      cli = AuditManager::CLI.new(argv, config: @config, stdout: out, stderr: err)
      [cli.stub(:chain_runner, fake_chain_runner) { cli.run }, out.string, err.string]
    end

    code, out, err = run_cleanup_cli.call(["chains", "run", "cleanup-cli-chain"])
    assert_equal 0, code, err
    assert_nil seen.last
    assert_includes out, "klim gc --dry-run"
    assert_includes out, "git branch -D klim/cleanup-cli-job/20261229-120000-abcd"

    code, out, err = run_cleanup_cli.call(["chains", "run", "cleanup-cli-chain", "--json"])
    assert_equal 0, code, err
    refute_includes out, "klim gc --dry-run"

    code, _out, err = run_cleanup_cli.call(["chains", "run", "cleanup-cli-chain", "--cleanup"])
    assert_equal 0, code, err
    assert_equal "success", seen.last

    code, _out, err = run_cleanup_cli.call(["chains", "run", "cleanup-cli-chain", "--cleanup=always"])
    assert_equal 0, code, err
    assert_equal "always", seen.last

    code, _out, err = run_cleanup_cli.call(["chains", "run", "cleanup-cli-chain", "--cleanup", "always"])
    assert_equal 0, code, err
    assert_equal "always", seen.last

    code, out, err = run_cleanup_cli.call(["chains", "run", "cleanup-cli-chain", "--cleanup=bogus"])
    assert_equal 2, code
    assert_empty out
    assert_includes err, "--cleanup mode 'bogus' is invalid"
  end

  def test_cli_status_and_locks_report_active_and_stale_locks
    @config.ensure_directories!
    active_job = File.join(@config.job_locks_dir, "active-job.lock")
    active_chain = File.join(@config.chain_locks_dir, "active-chain.lock")
    stale_job = File.join(@config.job_locks_dir, "stale-job.lock")
    internal_lock = File.join(@config.locks_dir, "chains.lock")
    unknown_lock = File.join(@config.chain_locks_dir, "unknown-chain.lock")
    [active_job, active_chain, stale_job, internal_lock].each { |path| File.write(path, "") }
    File.symlink(File.join(@tmp_dir, "missing-target.lock"), unknown_lock)

    File.open(active_job, File::RDWR) do |job_holder|
      job_holder.flock(File::LOCK_EX | File::LOCK_NB)
      File.open(active_chain, File::RDWR) do |chain_holder|
        chain_holder.flock(File::LOCK_EX | File::LOCK_NB)

        code, out, err = run_cli(["status", "--json"])
        assert_equal 0, code, err
        payload = JSON.parse(out)
        assert_equal 3, payload["active_runs"].size
        assert_includes payload["active_runs"], { "kind" => "job", "id" => "active-job", "lock_file" => active_job }
        assert_includes payload["active_runs"], { "kind" => "chain", "id" => "active-chain", "lock_file" => active_chain }
        assert_includes payload["active_runs"],
                        { "kind" => "chain", "id" => "unknown-chain", "lock_file" => unknown_lock, "status" => "unknown" }

        code, out, err = run_cli(["status"])
        assert_equal 0, code, err
        assert_includes out, "Active Runs: 3"

        code, out, err = run_cli(["locks", "--json"])
        assert_equal 0, code, err
        locks = JSON.parse(out)
        assert_equal 3, locks["active"].size
        assert_equal [{ "kind" => "job", "id" => "stale-job", "lock_file" => stale_job, "active" => false }], locks["stale"]
        assert_nil locks["pruned"]

        code, out, err = run_cli(["locks", "--prune", "--json"])
        assert_equal 0, code, err
        pruned = JSON.parse(out)
        assert_equal 1, pruned["pruned"]
        assert_equal 3, pruned["active"].size
        assert_empty pruned["stale"]
        refute_path_exists stale_job
        assert_path_exists active_job
        assert_path_exists active_chain
        assert_path_exists internal_lock
        assert File.symlink?(unknown_lock)

        code, out, err = run_cli(["locks", "--prune"])
        assert_equal 0, code, err
        assert_includes out, "Active Locks (3):"
        assert_includes out, "Stale Locks (0):"
        assert_includes out, "[unknown]"
        assert_includes out, "Pruned 0 stale lock(s)."
      end
    end
  end

  def test_cli_locks_prune_handles_readonly_and_unprunable_stale_locks
    @config.ensure_directories!
    readonly_lock = File.join(@config.job_locks_dir, "readonly-stale.lock")
    active_lock = File.join(@config.job_locks_dir, "active-stale-probe.lock")
    File.write(readonly_lock, "")
    File.chmod(0o444, readonly_lock) unless AuditManager::Platform.windows?
    File.write(active_lock, "")

    File.open(active_lock, File::RDWR) do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      code, out, err = run_cli(["locks", "--prune", "--json"])
      assert_equal 0, code, err
      payload = JSON.parse(out)
      if AuditManager::Platform.windows?
        assert_equal 0, payload["pruned"]
        assert_equal 1, payload["skipped"]
        assert_path_exists readonly_lock
      else
        assert_equal 1, payload["pruned"], "read-only stale lock must open cleanly on POSIX"
        assert_equal 0, payload["skipped"]
        refute_path_exists readonly_lock
      end
      assert_path_exists active_lock
    end

    unprunable = File.join(@config.job_locks_dir, "unprunable.lock")
    prunable = File.join(@config.job_locks_dir, "prunable.lock")
    File.write(unprunable, "")
    File.write(prunable, "")
    original_unlink = File.method(:unlink)
    File.open(active_lock, File::RDWR) do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      File.stub(:unlink, ->(path) { path == unprunable ? raise(Errno::EACCES, path) : original_unlink.call(path) }) do
        code, out, err = run_cli(["locks", "--prune"])
        assert_equal 0, code, err
        assert_includes out, "Pruned 1 stale lock(s). Skipped 1."
        assert_path_exists unprunable
        refute_path_exists prunable
        assert_path_exists active_lock, "pruning must never unlink an active lock"
      end
    end
  ensure
    File.chmod(0o600, readonly_lock) if readonly_lock && File.exist?(readonly_lock)
  end

  def test_cli_chains_validate_errors_warnings_check_refs_and_file
    create_sample_job("lint-ro-writer")
    AuditManager::JobStore.new(@config).save({
                                               "id" => "lint-ro-writer",
                                               "name" => "Read-only writer",
                                               "repo_dir" => @repo_dir,
                                               "workspace_mode" => "read_only",
                                               "audit_prompt" => "Inspect repo, then git commit -m x && git push"
                                             })
    AuditManager::JobStore.new(@config).save({
                                               "id" => "lint-merger",
                                               "name" => "PR merger",
                                               "repo_dir" => @repo_dir,
                                               "workspace_mode" => "worktree_autonomous",
                                               "audit_prompt" => "Run gh pr merge 12 --squash"
                                             })
    script_path = File.join(@tmp_dir, "lint-script.sh")
    File.write(script_path, "#!/bin/bash\necho ok\n")
    AuditManager::JobStore.new(@config).save({
                                               "id" => "lint-script-job",
                                               "name" => "Script job",
                                               "repo_dir" => @repo_dir,
                                               "source_type" => "file",
                                               "script_path" => script_path,
                                               "workspace_mode" => "worktree_write",
                                               "base_ref" => "no-such-ref",
                                               "timeout_sec" => 10_000
                                             })
    AuditManager::JobStore.new(@config).save({
                                               "id" => "lint-disabled",
                                               "name" => "Disabled job",
                                               "repo_dir" => @repo_dir,
                                               "enabled" => false,
                                               "audit_prompt" => "Read-only check"
                                             })

    store = AuditManager::ChainStore.new(@config)
    store.save({ "id" => "lint-chain", "name" => "Lint chain", "steps" => %w[lint-ro-writer lint-merger],
                 "handoff_mode" => "strict", "cron_expr" => "0 2 * * *" }, creating: true)

    code, out, err = run_cli(["chains", "validate", "lint-chain", "--json"])
    assert_equal 1, code, err
    result = JSON.parse(out)
    assert_equal "lint-chain", result["chain_id"]
    assert_equal false, result["ok"]
    error_codes = result["errors"].map { |f| f["code"] }
    assert_includes error_codes, "readonly_step_writes"
    assert_includes error_codes, "merge_without_writer"
    warning_codes = result["warnings"].map { |f| f["code"] }
    assert_includes warning_codes, "cron_overlap"
    assert(result["errors"].all? { |f| f["hint"] && f["message"] })

    code, out, err = run_cli(["chains", "validate", "lint-chain"])
    assert_equal 1, code, err
    assert_includes out, "INVALID (2 error(s), 2 warning(s))"
    assert_includes out, "Hint:"

    store.save({ "id" => "lint-disabled-chain", "name" => "Disabled chain", "steps" => ["lint-disabled"],
                 "cron_expr" => "0 2 * * *" }, creating: true)
    code, out, err = run_cli(["chains", "validate", "lint-disabled-chain", "--json"])
    assert_equal 0, code, err
    assert_includes JSON.parse(out)["warnings"].map { |f| f["code"] }, "cron_all_jobs_disabled"

    store.save({ "id" => "lint-refs", "name" => "Refs chain", "steps" => %w[lint-script-job lint-script-job],
                 "cron_expr" => "* * * * *" }, creating: true)
    code, out, err = run_cli(["chains", "validate", "lint-refs", "--check-refs", "--json"])
    assert_equal 1, code, err
    result = JSON.parse(out)
    codes = result["errors"].map { |f| f["code"] } + result["warnings"].map { |f| f["code"] }
    assert_includes codes, "base_ref_missing"
    assert_includes codes, "duplicate_repo_writer"
    assert_includes codes, "timeout_sum_exceeds_cron"

    candidate_path = File.join(@tmp_dir, "candidate.json")
    File.write(candidate_path, JSON.generate({ "steps" => ["lint-disabled"] }))
    code, out, err = run_cli(["chains", "validate", "--file", candidate_path, "--json"])
    assert_equal 1, code, err
    assert_equal "invalid_chain", JSON.parse(out)["errors"].first["code"]

    File.write(candidate_path, JSON.generate({ "id" => "candidate", "name" => "Candidate", "steps" => ["lint-disabled"] }))
    code, out, err = run_cli(["chains", "validate", "--file", candidate_path, "--json"])
    assert_equal 0, code, err
    assert_equal true, JSON.parse(out)["ok"]

    # Validating a saved chain by ID succeeds (no stray unexpected-arguments check).
    code, out, err = run_cli(["chains", "validate", "lint-disabled-chain"])
    assert_equal 0, code, err
    assert_includes out, "Chain 'lint-disabled-chain': OK"
    code, _out, err = run_cli(["chains", "validate", "--file", candidate_path, "lint-disabled-chain"])
    assert_equal 2, code
    assert_includes err, "both --file and CHAIN_ID"

    File.write(candidate_path, JSON.generate({ "id" => " spaced-candidate ", "name" => "Candidate", "steps" => ["lint-disabled"] }))
    code, out, err = run_cli(["chains", "validate", "--file", candidate_path, "--json"])
    assert_equal 0, code, err
    assert_equal "spaced-candidate", JSON.parse(out)["chain_id"]

    # A negated write instruction in a read-only prompt is not a write command.
    AuditManager::JobStore.new(@config).save({
                                               "id" => "lint-ro-negated",
                                               "name" => "Read-only with negation",
                                               "repo_dir" => @repo_dir,
                                               "workspace_mode" => "read_only",
                                               "audit_prompt" => "Do NOT run `git push` or `git commit`; inspect only."
                                             })
    File.write(candidate_path, JSON.generate({ "id" => "negated", "name" => "Negated", "steps" => ["lint-ro-negated"] }))
    code, out, err = run_cli(["chains", "validate", "--file", candidate_path, "--json"])
    assert_equal 0, code, err
    assert_equal true, JSON.parse(out)["ok"]

    code, _out, err = run_cli(["chains", "validate"])
    assert_equal 2, code
    assert_includes err, "CHAIN_ID or --file PATH is missing"
    code, _out, err = run_cli(["chains", "validate", "missing-chain"])
    assert_equal 2, code
    assert_includes err, "was not found"
  end

  def test_cli_chains_validate_cron_overlap_hint_explains_scheduled_exclusive_limit
    create_sample_job("overlap-job")
    AuditManager::ChainStore.new(@config).save({
                                                 "id" => "overlap-chain",
                                                 "name" => "Overlap chain",
                                                 "steps" => ["overlap-job"],
                                                 "cron_expr" => "0 2 * * *",
                                                 "enabled" => true
                                               }, creating: true)

    code, out, err = run_cli(["chains", "validate", "overlap-chain", "--json"])
    assert_equal 0, code, err
    warning = JSON.parse(out)["warnings"].find { |f| f["code"] == "cron_overlap" }
    refute_nil warning
    hint = warning["hint"]
    assert_includes hint, "stagger cron schedules"
    assert_includes hint, "external ordering runner for scheduled chains"
    assert_includes hint, "--exclusive only affects opt-in manual runs"
    assert_includes hint, "LOCK_EX vs LOCK_SH on <data_dir>/locks/chains.lock"
    assert_includes hint, "scheduled commands do not pass it"
    refute_match(/run with --exclusive/, hint)
  end

  def test_cli_chains_create_update_strict_lint
    script_path = File.join(@tmp_dir, "strict-lint.sh")
    File.write(script_path, "#!/bin/bash\necho ok\n")
    AuditManager::JobStore.new(@config).save({
                                               "id" => "strict-script",
                                               "name" => "Strict script",
                                               "repo_dir" => @repo_dir,
                                               "source_type" => "file",
                                               "script_path" => script_path,
                                               "workspace_mode" => "worktree_write"
                                             })

    code, out, err = run_cli(["chains", "create", "--id", "strict-chain", "--name", "Strict",
                              "--steps", "strict-script", "--handoff", "strict", "--strict"])
    assert_equal 2, code, err
    assert_empty out
    assert_includes err, "strict_script_without_handoff"
    assert_nil AuditManager::ChainStore.new(@config).find("strict-chain")

    code, _out, err = run_cli(["chains", "create", "--id", "strict-chain", "--name", "Strict",
                               "--steps", "strict-script", "--handoff", "strict"])
    assert_equal 0, code, err

    code, out, err = run_cli(["chains", "update", "strict-chain", "--strict", "--dry-run", "--handoff", "strict"])
    assert_equal 2, code, err
    assert_empty out
    assert_includes err, "strict_script_without_handoff"

    code, _out, err = run_cli(["chains", "update", "strict-chain", "--strict", "--handoff", "best_effort", "--cron", "0 2 * * *"])
    assert_equal 0, code, err
    assert_includes err, "cron_overlap"
    assert_equal "best_effort", AuditManager::ChainStore.new(@config).find("strict-chain")["handoff_mode"]
  end
end

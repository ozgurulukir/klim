# frozen_string_literal: true

require_relative "test_helper"

class RunnerTest < AuditManagerTestCase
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
    lock_path = File.join(@config.job_locks_dir, "slow-job.lock")
    File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |f|
      assert f.flock(File::LOCK_EX | File::LOCK_NB)
      skipped_rec = runner.run_job("slow-job")
      assert_equal "skipped_locked", skipped_rec["status"]
      assert_nil skipped_rec["report_file"]
      f.flock(File::LOCK_UN)
    end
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
    assert_empty Dir.glob(File.join(@config.chain_locks_dir, "*"))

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
      expected_assignment = "Intent='audit $(touch MARKER) `touch MARKER2` \"quote\"'"
      assert_includes script, expected_assignment
      intent_line = script.lines.grep(/echo "- Intent:/).first
      refute_nil intent_line
      assert_equal 'echo "- Intent: $Intent"', intent_line.strip
      refute_includes intent_line, "MARKER"
      marker_lines = script.lines.select { |line| line.include?("$(touch MARKER)") }
      assert_equal 1, marker_lines.size
      assert marker_lines.first.start_with?("Intent='"), "expected $(touch MARKER) only inside single-quoted Intent assignment"
      _o, syntax_err, status = Open3.capture3("bash", "-n", stdin_data: script)
      assert_predicate status, :success?, "generated bash draft has syntax error: #{syntax_err}"
    end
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
    rec = AuditManager::AgentRegistry.stub(:validate_agent_args!, ->(*, **) { raise boom }) do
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
    lock_path = File.join(@config.job_locks_dir, "dry-locked-job.lock")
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
    calls = 0
    runner = AuditManager::Runner.new(config: @config)
    AuditManager::GitInspector.stub(:inspect_repo, lambda { |*|
      calls += 1
      raise inspection_error
    }) do
      AuditManager::AgentRegistry.stub(:resolve_binary, "/fake/agy") do
        runner.stub(:execute_with_timeout, ["prompt ran", "", 0, "ok"]) do
          rec = runner.run_job("bad-inspect-prompt-job")
          assert_equal "ok", rec["status"]
          refute_nil rec["report_file"]
          assert_includes File.read(rec["report_file"]), "prompt ran"
          err_log = rec["report_file"].sub(/\.md\z/, ".err.log")
          assert_equal 1, File.read(err_log).scan("Git inspection error").size
        end
      end
    end
    assert_equal 1, calls, "read_only prompt job must inspect repo exactly once"
    history = AuditManager::HistoryStore.new(@config).all
    assert_equal 1, history.size
    assert_equal "bad-inspect-prompt-job", history.first["job_id"]
    assert_equal "ok", history.first["status"]
  end

  def test_runner_read_only_prompt_job_inspects_once_and_does_not_duplicate_stderr_on_missing_binary
    store = AuditManager::JobStore.new(@config)
    store.save(
      {
        "id" => "missing-bin-inspect-job", "name" => "Missing Bin Inspect", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "agy",
        "agent_bin" => "/missing/agy", "audit_prompt" => "do work", "timeout_sec" => 30
      },
      creating: true
    )

    inspection_error = Encoding::CompatibilityError.new("invalid byte sequence in UTF-8")
    calls = 0
    runner = AuditManager::Runner.new(config: @config)
    AuditManager::GitInspector.stub(:inspect_repo, lambda { |*|
      calls += 1
      raise inspection_error
    }) do
      AuditManager::AgentRegistry.stub(:resolve_binary, nil) do
        rec = runner.run_job("missing-bin-inspect-job")
        assert_equal "error", rec["status"]
        assert_equal 127, rec["exit_code"]
        err_log = rec["report_file"].sub(/\.md\z/, ".err.log")
        assert_equal 1, File.read(err_log).scan("Git inspection error").size
      end
    end
    assert_equal 1, calls
  end

  def test_runner_re_reads_job_under_lock_before_executing
    store = AuditManager::JobStore.new(@config)
    store.save(
      {
        "id" => "toctou-deleted-job", "name" => "TOCTOU Deleted", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
      },
      inline_script: "#!/usr/bin/env bash\necho ok\n",
      creating: true
    )

    runner = AuditManager::Runner.new(config: @config)
    original_find = store.method(:find)
    job_store = runner.instance_variable_get(:@job_store)
    calls = 0
    job_store.stub(:find, lambda { |id|
      calls += 1
      calls == 1 ? original_find.call(id) : nil
    }) do
      err = assert_raises(AuditManager::ValidationError) do
        runner.run_job("toctou-deleted-job")
      end
      assert_includes err.message, "not found"
    end
    assert_equal 2, calls

    stale_job = original_find.call("toctou-deleted-job")
    updated_job = stale_job.merge("name" => "Updated Name")
    seen_name = nil
    calls = 0
    job_store.stub(:find, lambda { |_id|
      calls += 1
      calls == 1 ? stale_job : updated_job
    }) do
      runner.stub(:execute_locked_job, ->(live_job, **_kwargs) { seen_name = live_job["name"] }) do
        runner.run_job("toctou-deleted-job")
      end
    end
    assert_equal "Updated Name", seen_name
  end

  def test_runner_rejects_empty_script_path_for_file_and_inline_jobs
    runner = AuditManager::Runner.new(config: @config)
    %w[file inline].each do |source_type|
      job = {
        "id" => "empty-script-#{source_type}",
        "name" => "Empty Script #{source_type}",
        "repo_dir" => @repo_dir,
        "source_type" => source_type,
        "script_path" => "   ",
        "audit_prompt" => "must not run as prompt",
        "timeout_sec" => 30
      }

      [false, true].each do |dry_run|
        ENV["AUDIT_DRY_RUN"] = dry_run ? "1" : "0"
        begin
          _out, err, code, status = runner.send(:run_script, job)
          assert_equal 127, code
          assert_equal "error", status
          assert_includes err, "script_path is empty"
        ensure
          ENV.delete("AUDIT_DRY_RUN")
        end
      end
    end
  end

  def test_runner_cmd_script_command_rejects_control_and_quote_chars
    runner = AuditManager::Runner.new(config: @config)
    ["C:/tmp/a\r\nb.cmd", "C:/tmp/a\nb.cmd", "C:/tmp/a\"b.cmd"].each do |bad_path|
      err = assert_raises(AuditManager::ValidationError) do
        runner.send(:cmd_script_command, bad_path)
      end
      assert_includes err.message, "disallowed control or quote characters"
    end
  end

  def test_runner_validates_agent_args_before_executing_a_script_job
    # Issue #261: the shipped runner scripts are trusted wrappers that do not
    # re-enforce the agent_args denylist. This pins the contract they rely on:
    # Runner#run_script rejects dangerous agent_args with the Ruby validator
    # *before* the script is spawned, so a rejected job has no side effects.
    marker = File.join(@tmp_dir, "dangerous-args-script-ran")
    script_path = File.join(@tmp_dir, "dangerous-args.sh")
    File.write(script_path, "#!/usr/bin/env bash\nset -euo pipefail\ntouch '#{marker}'\n")
    File.chmod(0o755, script_path)

    AuditManager::JobStore.new(@config).save(
      { "id" => "dangerous-args-job", "name" => "Dangerous Args", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "file", "script_path" => script_path,
        "agent_type" => "codex", "agent_args" => "--model o3",
        "timeout_sec" => 30 }, creating: true
    )
    # Save-time validation now rejects dangerous flags, so seed a legacy
    # jobs.json record directly to exercise the Runner's runtime gate.
    jobs = AuditManager::AtomicFile.load_records(@config.jobs_file, "jobs.json")
    jobs.first["agent_args"] = "--dangerously-bypass-approvals-and-sandbox"
    AuditManager::AtomicFile.write_json(@config.jobs_file, jobs)

    rec = AuditManager::Runner.new(config: @config).run_job("dangerous-args-job")

    assert_equal "error", rec["status"]
    assert_includes File.read(rec["report_file"]), "sandbox/approval override flag"
    refute_path_exists marker, "the script must not run when agent_args validation fails"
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

  def test_runner_and_chain_runner_support_injected_clock_and_id_generators
    create_sample_job("deterministic-job")
    AuditManager::ChainStore.new(@config).save(
      { "id" => "deterministic-chain", "name" => "Deterministic Chain",
        "steps" => ["deterministic-job"], "enabled" => true },
      creating: true
    )

    fixed_time = Time.utc(2026, 7, 15, 8, 30, 45)
    dry_config = AuditManager::Config.new(data_dir: @data_dir, dry_run: true)

    runner = AuditManager::Runner.new(
      config: dry_config,
      clock: -> { fixed_time },
      id_generator: -> { "fixed-run-id-001" }
    )
    rec = runner.run_job("deterministic-job")

    assert_equal "ok", rec["status"]
    assert_equal "fixed-run-id-001", rec["run_id"]
    assert_equal fixed_time.iso8601, rec["timestamp"]
    assert_includes File.basename(rec["report_file"]), "20260715-083045"

    chain_runner = AuditManager::ChainRunner.new(
      config: dry_config,
      clock: -> { fixed_time },
      id_hex_generator: ->(_n) { "abcdef" }
    )
    manifest = chain_runner.run_chain("deterministic-chain")

    assert_equal "ok", manifest["status"]
    assert_equal "20260715-083045-abcdef", manifest["chain_run_id"]
    assert_equal fixed_time.utc.iso8601, manifest["started_at"]
    assert_equal fixed_time.utc.iso8601, manifest["finished_at"]
  end

  def test_runner_persists_interrupted_report_history_and_preserved_worktree
    job_store = AuditManager::JobStore.new(@config)
    job_store.save({
                     "id" => "interrupted-wt-job", "name" => "Interrupted Worktree Job", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "agy",
                     "agent_bin" => RbConfig.ruby, "audit_prompt" => "work", "timeout_sec" => 30,
                     "workspace_mode" => "worktree_autonomous"
                   }, creating: true)

    boom = AuditManager::ProcessRunner.annotate_signal_exception(SignalException.new("TERM"), 424_242)
    runner = AuditManager::Runner.new(config: @config)
    _out, err = capture_io do
      runner.stub(:execute_with_timeout, ->(*) { raise boom }) do
        assert_raises(SignalException) { runner.run_job("interrupted-wt-job") }
      end
    end

    history = AuditManager::HistoryStore.new(@config).all(limit: 1).first
    assert_equal "interrupted", history["status"]
    assert_nil history["exit_code"]
    assert_equal "interrupted-wt-job", history["job_id"]
    assert history["worktree_branch"].to_s.start_with?("klim/interrupted-wt-job/")

    metas = Dir.children(@config.worktree_meta_dir).map do |name|
      JSON.parse(File.read(File.join(@config.worktree_meta_dir, name)))
    end
    worktree_meta = metas.find { |meta| meta["branch"] == history["worktree_branch"] }
    assert worktree_meta, "interrupted worktree metadata must be preserved"
    assert_path_exists worktree_meta["worktree_dir"]

    report = File.read(history["report_file"])
    assert_includes report, "interrupted"
    assert_includes report, "child_pid=424242"
    assert_includes report, worktree_meta["worktree_dir"]
    assert_includes report, worktree_meta["branch"]
    assert_includes err, "child_pid=424242"
    assert_includes err, worktree_meta["branch"]

    branches, _b_err, b_st = Open3.capture3("git", "branch", "--list", worktree_meta["branch"], chdir: @repo_dir)
    assert_predicate b_st, :success?
    assert_includes branches, worktree_meta["branch"]
  end

  def test_runner_reuses_committed_history_when_signal_lands_after_append_in_standalone_run
    job = {
      "id" => "standalone-append-job", "name" => "Standalone Append Job", "enabled" => true,
      "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
    }
    AuditManager::JobStore.new(@config).save(job, inline_script: "#!/usr/bin/env bash\necho '# Standalone'\n", creating: true)

    runner = AuditManager::Runner.new(config: @config)
    original_append = runner.method(:append_history)
    flaky_append = lambda do |record|
      original_append.call(record)
      raise Interrupt
    end
    capture_io do
      runner.stub(:append_history, flaky_append) do
        assert_raises(Interrupt) { runner.run_job("standalone-append-job") }
      end
    end

    history = AuditManager::HistoryStore.new(@config).all
    assert_equal 1, history.size
    assert_equal "ok", history.first["status"]
    assert_equal "standalone-append-job", history.first["job_id"]
    assert_path_exists history.first["report_file"]
  end

  def test_runner_default_branch_base_resolution_and_metadata
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    first_commit = `git -C #{@repo_dir} rev-parse HEAD`.strip
    File.write(File.join(@repo_dir, "head_only.txt"), "head only\n")
    assert_system("git", "add", "head_only.txt", chdir: @repo_dir)
    assert_system("git", "commit", "-m", "head only", chdir: @repo_dir)
    assert_system("git", "update-ref", "refs/remotes/origin/main", first_commit, chdir: @repo_dir)
    assert_system("git", "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main", chdir: @repo_dir)

    script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      test ! -f head_only.txt
      test "${AUDIT_BASE_REF}" = "origin/main"
      echo "from default" > from_default.txt
    SH
    AuditManager::JobStore.new(@config).save(
      {
        "id" => "default-base-job", "name" => "Default Base Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "workspace_mode" => "worktree_write",
        "timeout_sec" => 30
      },
      inline_script: script, creating: true
    )

    rec = AuditManager::Runner.new(config: @config).run_job("default-base-job")
    assert_equal "ok", rec["status"], File.read(rec["report_file"])
    assert_equal "origin/main", rec["worktree_base_ref"]
    assert_equal "default_branch", rec["worktree_base_source"]
    assert_equal "main", rec["default_branch"]
    assert_equal first_commit[0, 7], rec["base_commit"]
    assert_equal false, rec["dirty_tree"]
    report = File.read(rec["report_file"])
    assert_includes report, "**Default Branch:** `main`"
    assert_includes report, "**Base Ref:** `origin/main` (source: default_branch)"

    history = AuditManager::HistoryStore.new(@config).all
    assert_equal 1, history.size
    assert_equal "main", history.first["default_branch"]
    assert_equal first_commit[0, 7], history.first["base_commit"]
    assert_equal false, history.first["dirty_tree"]

    prompt = AuditManager::Runner.new(config: @config).send(
      :build_contextual_prompt, "Fix issue", @repo_dir,
      { "commit" => { "hash" => "abc1234", "message" => "init" }, "default_branch" => "main", "dirty_tree" => false },
      worktree: { path: @repo_dir, branch: "klim/default-base-job/20261229-120000-abcd", base_ref: "origin/main" },
      workspace_mode: "worktree_write", job_id: "default-base-job"
    )
    assert_includes prompt, "- Default Branch: main"
    assert_includes prompt, "klim(default-base-job): automated changes"
    assert_includes prompt, "--no-verify"
    assert_includes prompt, "KLIM_RUN_HOOKS=1"
    assert_includes prompt, "KLIM_AUTOCOMMIT=0"
    assert_includes prompt, "format/lint/test gate"
  end

  def test_runner_opt_in_fetch_runs_inert_fetch_and_records_failure
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    `git -C #{@repo_dir} update-ref refs/remotes/origin/main HEAD`
    AuditManager::JobStore.new(@config).save(
      {
        "id" => "fetch-opt-in-job", "name" => "Fetch Opt In Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "workspace_mode" => "worktree_write",
        "base_ref" => "origin/main", "timeout_sec" => 30
      },
      inline_script: "#!/usr/bin/env bash\necho '# fetched'\necho fetched > fetched.txt\n", creating: true
    )

    ENV["KLIM_FETCH_BEFORE_RUN"] = "1"
    original_capture = AuditManager::ProcessRunner.method(:capture)
    fetch_calls = []
    success_spy = lambda do |*args, **kwargs|
      fetch_calls << [args, kwargs] if args.include?("fetch")
      if args.include?("fetch")
        ["", "", AuditManager::ProcessRunner::ResultStatus.new(0)]
      else
        original_capture.call(*args, **kwargs)
      end
    end
    rec = AuditManager::ProcessRunner.stub(:capture, success_spy) do
      AuditManager::Runner.new(config: @config).run_job("fetch-opt-in-job")
    end
    assert_equal "ok", rec["status"]
    assert_equal "origin/main", rec["worktree_base_ref"]
    assert_equal 1, fetch_calls.size
    args, kwargs = fetch_calls.first
    assert_equal %w[fetch --prune origin], args.last(3)
    assert_includes args, "core.hooksPath=#{AuditManager::WorktreeManager.no_hooks_dir(@config.data_dir)}"
    assert kwargs[:env].key?("GIT_CONFIG_COUNT")

    failure_spy = lambda do |*f_args, **f_kwargs|
      if f_args.include?("fetch")
        ["", "fatal: unable to access 'origin'\n", AuditManager::ProcessRunner::ResultStatus.new(128)]
      else
        original_capture.call(*f_args, **f_kwargs)
      end
    end
    failed_rec = AuditManager::ProcessRunner.stub(:capture, failure_spy) do
      AuditManager::Runner.new(config: @config).run_job("fetch-opt-in-job")
    end
    assert_equal "error", failed_rec["status"]
    assert_equal 1, failed_rec["exit_code"]
    assert_includes File.read(failed_rec["report_file"]), "Cannot fetch origin"
    assert_includes File.read(failed_rec["report_file"]), "KLIM_FETCH_BEFORE_RUN"
    assert_equal "error", AuditManager::HistoryStore.new(@config).all.first["status"]
  end

  def test_runner_dirty_and_wrong_branch_warnings_and_clean_repo_refusal
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    `git -C #{@repo_dir} update-ref refs/remotes/origin/main HEAD`
    `git -C #{@repo_dir} symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main`
    assert_system("git", "checkout", "-b", "feature", chdir: @repo_dir)
    File.write(File.join(@repo_dir, "dirty.txt"), "uncommitted\n")

    AuditManager::JobStore.new(@config).save(
      {
        "id" => "safety-job", "name" => "Safety Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "workspace_mode" => "worktree_write",
        "timeout_sec" => 30
      },
      inline_script: "#!/usr/bin/env bash\necho '# safety'\n", creating: true
    )

    _out, warning = capture_io do
      @allowed_rec = AuditManager::Runner.new(config: @config).run_job("safety-job")
    end
    assert_equal "ok", @allowed_rec["status"]
    assert_includes warning, "dirty working tree"
    assert_includes warning, "instead of default branch 'main'"
    assert_equal "main", @allowed_rec["default_branch"]
    assert_equal true, @allowed_rec["dirty_tree"]
    refute_nil @allowed_rec["base_commit"]

    ENV["KLIM_REQUIRE_CLEAN_REPO"] = "1"
    refused = nil
    _out, refusal_warning = capture_io do
      refused = AuditManager::Runner.new(config: @config).run_job("safety-job")
    end
    assert_empty refusal_warning, "a refusal should not also emit advisory warnings"
    assert_equal "error", refused["status"]
    assert_equal 1, refused["exit_code"]
    refusal_text = File.read(refused["report_file"])
    assert_includes refusal_text, "KLIM_REQUIRE_CLEAN_REPO=1"
    assert_includes refusal_text, "dirty tree"
    assert_includes refusal_text, "instead of default branch 'main'"
    assert_includes refusal_text, "KLIM_REQUIRE_CLEAN_REPO=0"
    assert_equal "error", AuditManager::HistoryStore.new(@config).all.first["status"]

    # Dry-run bypasses the gate entirely.
    ENV["AUDIT_DRY_RUN"] = "1"
    dry = AuditManager::Runner.new(config: @config).run_job("safety-job")
    assert_equal "ok", dry["status"]
    ENV.delete("AUDIT_DRY_RUN")
    ENV.delete("KLIM_REQUIRE_CLEAN_REPO")

    # Chain manifest step entries answer "what was this branch cut from?".
    AuditManager::ChainStore.new(@config).save(
      { "id" => "safety-chain", "name" => "Safety Chain", "steps" => ["safety-job"], "enabled" => false },
      creating: true
    )
    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("safety-chain")
    assert_equal "ok", manifest["status"]
    step = manifest["steps"].first
    assert_equal "main", step["default_branch"]
    assert_equal @allowed_rec["base_commit"], step["base_commit"]
    assert_equal true, step["dirty_tree"]
    chain_json = JSON.parse(run_cli(["chains", "runs", "safety-chain", "--json"])[1])
    assert_equal "main", chain_json.first["steps"].first["default_branch"]
    assert_equal @allowed_rec["base_commit"], chain_json.first["steps"].first["base_commit"]
    assert_equal true, chain_json.first["steps"].first["dirty_tree"]
  end

  def test_runner_detached_head_warning_and_clean_repo_refusal
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    assert_system("git", "checkout", "--detach", "HEAD", chdir: @repo_dir)
    assert_nil AuditManager::GitInspector.inspect_detailed(@repo_dir)["default_branch"]

    AuditManager::JobStore.new(@config).save(
      {
        "id" => "detached-job", "name" => "Detached Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "workspace_mode" => "worktree_write",
        "timeout_sec" => 30
      },
      inline_script: "#!/usr/bin/env bash\necho '# detached'\necho detached > detached.txt\n", creating: true
    )

    _out, warning = capture_io do
      @allowed_rec = AuditManager::Runner.new(config: @config).run_job("detached-job")
    end
    assert_equal "ok", @allowed_rec["status"]
    assert_includes warning, "detached HEAD"
    assert_includes warning, "no reliable branch was detected, so the worktree base may fall back to HEAD"
    assert_nil @allowed_rec["default_branch"]
    assert_equal false, @allowed_rec["dirty_tree"]
    assert_equal "HEAD", @allowed_rec["worktree_base_ref"]
    assert_equal "head", @allowed_rec["worktree_base_source"]

    ENV["KLIM_REQUIRE_CLEAN_REPO"] = "1"
    refused = nil
    _out, refusal_warning = capture_io do
      refused = AuditManager::Runner.new(config: @config).run_job("detached-job")
    end
    assert_empty refusal_warning, "a refusal should not also emit advisory warnings"
    assert_equal "error", refused["status"]
    assert_equal 1, refused["exit_code"]
    refusal_text = File.read(refused["report_file"])
    assert_includes refusal_text, "KLIM_REQUIRE_CLEAN_REPO=1"
    assert_includes refusal_text, "detached HEAD"
    assert_includes refusal_text, "check out the default branch before running"
    refute_includes refusal_text, "set base_ref explicitly"
    assert_includes refusal_text, "KLIM_REQUIRE_CLEAN_REPO=0"
    assert_equal "error", AuditManager::HistoryStore.new(@config).all.first["status"]

    runner = AuditManager::Runner.new(config: @config)
    non_repo = { "exists" => true, "is_git_repo" => false, "branch" => nil, "default_branch" => nil, "dirty_tree" => false }
    assert_nil runner.send(:clean_repo_refusal, { "id" => "detached-job" }, non_repo)
    assert_nil runner.send(:clean_repo_refusal, { "id" => "detached-job" }, nil)
    ENV.delete("KLIM_REQUIRE_CLEAN_REPO")
  end

  def test_runner_detached_head_with_known_default_branch_names_it_in_warning_and_refusal
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    assert_system("git", "update-ref", "refs/remotes/origin/main", "HEAD", chdir: @repo_dir)
    assert_system("git", "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main", chdir: @repo_dir)
    assert_system("git", "checkout", "--detach", "HEAD", chdir: @repo_dir)
    detailed = AuditManager::GitInspector.inspect_detailed(@repo_dir)
    assert_equal "HEAD", detailed["branch"]
    assert_equal "main", detailed["default_branch"]

    AuditManager::JobStore.new(@config).save(
      {
        "id" => "detached-known-job", "name" => "Detached Known Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "workspace_mode" => "worktree_write",
        "timeout_sec" => 30
      },
      inline_script: "#!/usr/bin/env bash\necho '# detached known'\necho known > known.txt\n", creating: true
    )

    _out, warning = capture_io do
      @allowed_rec = AuditManager::Runner.new(config: @config).run_job("detached-known-job")
    end
    assert_equal "ok", @allowed_rec["status"]
    assert_equal 1, warning.lines.grep(/detached HEAD/).size
    assert_includes warning, "the default branch 'main' or HEAD"
    assert_equal "main", @allowed_rec["default_branch"]
    assert_equal "origin/main", @allowed_rec["worktree_base_ref"]

    ENV["KLIM_REQUIRE_CLEAN_REPO"] = "1"
    refused = nil
    _out, refusal_warning = capture_io do
      refused = AuditManager::Runner.new(config: @config).run_job("detached-known-job")
    end
    assert_empty refusal_warning
    assert_equal "error", refused["status"]
    refusal_text = File.read(refused["report_file"])
    assert_includes refusal_text, "detached HEAD"
    assert_includes refusal_text, "the default branch 'main' or HEAD"
    assert_includes refusal_text, "check out 'main' before running"
    refute_includes refusal_text, "set base_ref explicitly"
  end

  def test_runner_clean_repo_refusal_treats_nil_branch_in_git_repo_as_detached
    ENV["KLIM_REQUIRE_CLEAN_REPO"] = "1"
    runner = AuditManager::Runner.new(config: @config)
    detailed = { "exists" => true, "is_git_repo" => true, "branch" => nil, "default_branch" => "main", "dirty_tree" => false }
    job = { "id" => "nil-branch-job" }

    _out, warning = capture_io { runner.send(:warn_worktree_safety!, job, detailed) }
    assert_equal 1, warning.lines.grep(/detached HEAD/).size
    assert_includes warning, "the default branch 'main' or HEAD"

    refusal = runner.send(:clean_repo_refusal, job, detailed)
    assert_includes refusal, "detached HEAD or its branch is unknown"
    assert_includes refusal, "the default branch 'main' or HEAD"
    assert_includes refusal, "check out 'main' before running"
    refute_includes refusal, "set base_ref explicitly"
  end

  def test_runner_require_clean_repo_zero_allows_clean_detached_head_without_refusal
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    assert_system("git", "checkout", "--detach", "HEAD", chdir: @repo_dir)
    AuditManager::JobStore.new(@config).save(
      {
        "id" => "detached-allowed-job", "name" => "Detached Allowed Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "workspace_mode" => "worktree_write",
        "timeout_sec" => 30
      },
      inline_script: "#!/usr/bin/env bash\necho '# detached allowed'\necho allowed > allowed.txt\n", creating: true
    )

    ENV["KLIM_REQUIRE_CLEAN_REPO"] = "0"
    rec = nil
    _out, warning = capture_io do
      rec = AuditManager::Runner.new(config: @config).run_job("detached-allowed-job")
    end
    assert_equal "ok", rec["status"]
    # KLIM_REQUIRE_CLEAN_REPO=0 keeps the warn-only default: advisory warning
    # is emitted, but no refusal or detached-HEAD error is recorded.
    assert_equal 1, warning.lines.grep(/detached HEAD/).size
    refute_includes warning, "Cannot run job"
    assert_equal "HEAD", rec["worktree_base_ref"]
    refute_includes File.read(rec["report_file"]), "detached HEAD"
    refute_includes File.read(rec["report_file"]), "KLIM_REQUIRE_CLEAN_REPO=1"
  end

  def test_runner_explicit_base_ref_does_not_bypass_clean_detached_head_refusal
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    assert_system("git", "update-ref", "refs/remotes/origin/main", "HEAD", chdir: @repo_dir)
    assert_system("git", "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main", chdir: @repo_dir)
    assert_system("git", "checkout", "--detach", "HEAD", chdir: @repo_dir)
    AuditManager::JobStore.new(@config).save(
      {
        "id" => "detached-base-ref-job", "name" => "Detached Base Ref Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "workspace_mode" => "worktree_write",
        "base_ref" => "origin/main", "timeout_sec" => 30
      },
      inline_script: "#!/usr/bin/env bash\necho '# detached base ref'\n", creating: true
    )

    ENV["KLIM_REQUIRE_CLEAN_REPO"] = "1"
    refused = nil
    _out, warning = capture_io do
      refused = AuditManager::Runner.new(config: @config).run_job("detached-base-ref-job")
    end
    assert_empty warning
    assert_equal "error", refused["status"]
    refusal_text = File.read(refused["report_file"])
    assert_includes refusal_text, "detached HEAD"
    assert_includes refusal_text, "check out 'main' before running"
    refute_includes refusal_text, "set base_ref explicitly"
  end

  def test_runner_autocommit_skipped_is_recorded_in_history
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    AuditManager::JobStore.new(@config).save(
      {
        "id" => "no-autocommit-history-job", "name" => "No Autocommit History Job", "enabled" => true,
        "repo_dir" => @repo_dir, "source_type" => "inline", "workspace_mode" => "worktree_write",
        "timeout_sec" => 30
      },
      inline_script: "#!/usr/bin/env bash\necho '# leftover'\necho leftover > leftover.txt\n", creating: true
    )

    ENV["KLIM_AUTOCOMMIT"] = "0"
    rec = nil
    capture_io { rec = AuditManager::Runner.new(config: @config).run_job("no-autocommit-history-job") }
    assert_equal "ok", rec["status"]
    assert_equal true, rec["autocommit_skipped"]
    history = AuditManager::HistoryStore.new(@config).all.first
    assert_equal true, history["autocommit_skipped"]
    assert_equal rec["worktree_branch"], history["worktree_branch"]
  end

  private

  def assert_system(*cmd, chdir:)
    _out, err, st = Open3.capture3(*cmd, chdir: chdir)
    assert_predicate st, :success?, "#{cmd.join(" ")} failed: #{err}"
  end
end

# frozen_string_literal: true

require_relative "test_helper"

class DraftingTest < AuditManagerTestCase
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

  def test_api_and_form_jobs_reject_codex_profile_flag_when_agent_type_omitted_or_explicit
    saved_type = ENV["AUDIT_DEFAULT_AGENT_TYPE"]
    ENV["AUDIT_DEFAULT_AGENT_TYPE"] = "codex"
    store = AuditManager::JobStore.new(@config)

    begin
      # Omitted agent_type inherits AUDIT_DEFAULT_AGENT_TYPE=codex when saved,
      # so ingestion must validate against codex rather than the conservative fallback.
      post "/api/jobs", JSON.generate({
                                        "id" => "api-default-codex", "name" => "Default Codex", "repo_dir" => @repo_dir,
                                        "source_type" => "prompt", "audit_prompt" => "x",
                                        "agent_args" => "-p danger-full-auto"
                                      }), "CONTENT_TYPE" => "application/json"
      assert_equal 422, last_response.status
      assert_includes JSON.parse(last_response.body)["errors"].first, "'-p'"
      assert_nil store.find("api-default-codex")

      post "/jobs", {
        "id" => "form-default-codex", "name" => "Default Codex", "repo_dir" => @repo_dir,
        "source_type" => "prompt", "audit_prompt" => "x",
        "agent_args" => "-p danger-full-auto"
      }
      assert_equal 422, last_response.status
      assert_includes last_response.body, "sandbox/approval override flag"
      assert_nil store.find("form-default-codex")

      # Explicit codex is rejected on both endpoints as well.
      post "/api/jobs", JSON.generate({
                                        "id" => "api-explicit-codex", "name" => "Explicit Codex", "repo_dir" => @repo_dir,
                                        "source_type" => "prompt", "audit_prompt" => "x", "agent_type" => "codex",
                                        "agent_args" => "-p danger-full-auto"
                                      }), "CONTENT_TYPE" => "application/json"
      assert_equal 422, last_response.status
      assert_includes JSON.parse(last_response.body)["errors"].first, "'-p'"
      assert_nil store.find("api-explicit-codex")

      post "/jobs", {
        "id" => "form-explicit-codex", "name" => "Explicit Codex", "repo_dir" => @repo_dir,
        "source_type" => "prompt", "audit_prompt" => "x", "agent_type" => "codex",
        "agent_args" => "-p danger-full-auto"
      }
      assert_equal 422, last_response.status
      assert_includes last_response.body, "sandbox/approval override flag"
      assert_nil store.find("form-explicit-codex")
    ensure
      saved_type.nil? ? ENV.delete("AUDIT_DEFAULT_AGENT_TYPE") : ENV["AUDIT_DEFAULT_AGENT_TYPE"] = saved_type
    end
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

  def test_drafting_pipeline_dry_run_bash_script_escapes_intent_metacharacters
    drafter = AuditManager::ResourceDrafter.new(config: @config)
    syntax = ->(_content, **_opts) { { ok: true, error: nil } }
    intent = "audit $(calc) `tick` \"quote\" $env:X it's\nWrite-Output pwned"

    @config.stub(:default_script_ext, ".sh") do
      drafter.instance_variable_get(:@script_store).stub(:check_syntax, syntax) do
        result = drafter.send(:dry_run_script, intent, "agy")
        script = result.dig("draft", "content")
        refute_nil script

        flat = "audit $(calc) `tick` \"quote\" $env:X it's Write-Output pwned"
        expected_assignment = "Intent='audit $(calc) `tick` \"quote\" $env:X it'\\''s Write-Output pwned'"
        assert_includes script, expected_assignment

        intent_line = script.lines.grep(/echo "- Intent:/).first
        refute_nil intent_line
        assert_equal 'echo "- Intent: $Intent"', intent_line.strip
        refute_includes intent_line, "calc"
        refute_includes intent_line, "$env"

        # CR/LF collapsed and $(...) confined to the single-quoted assignment.
        refute(script.lines.any? { |line| line.strip == "Write-Output pwned" })
        calc_lines = script.lines.select { |line| line.include?("$(calc)") }
        assert_equal 1, calc_lines.size
        assert calc_lines.first.start_with?("Intent='"),
               "expected $(calc) only inside single-quoted Intent assignment: #{calc_lines.first.inspect}"

        _o, syntax_err, status = Open3.capture3("bash", "-n", stdin_data: script)
        assert_predicate status, :success?, "generated bash draft has syntax error: #{syntax_err}"

        marker = File.join(@tmp_dir, "bash-intent-marker")
        env = { "AUDIT_JOB_ID" => "draft-job", "AUDIT_REPO_DIR" => @repo_dir }
        executable_probe = script.gsub("$(calc)", "$(touch #{Shellwords.escape(marker)})")
        out, exec_err, exec_status = Open3.capture3(env, "bash", "-c", executable_probe)
        assert_predicate exec_status, :success?, "generated bash draft failed: #{exec_err}"
        refute_path_exists marker, "intent metacharacters executed instead of staying literal"
        probe_intent = flat.sub("$(calc)", "$(touch #{Shellwords.escape(marker)})")
        assert_includes out, "- Intent: #{probe_intent}"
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
    assert_equal 30, value.call(" 30 ")
    assert_equal 0, value.call("10abc")
    assert_equal 0, value.call("1e999")
    assert_equal 0, value.call("\xFF".dup.force_encoding(Encoding::UTF_8))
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
end

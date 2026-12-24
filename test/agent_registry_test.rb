# frozen_string_literal: true

require_relative "test_helper"

class AgentRegistryTest < AuditManagerTestCase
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

  def test_agent_registry_codex_read_only_always_pins_sandbox_after_extras
    reg = AuditManager::AgentRegistry
    ["", "--sandbox danger-full-access", "--sandbox=danger-full-access", "-sdanger-full-access", "--yolo"].each do |args|
      cmd = reg.build_command(agent_type: "codex", agent_bin: "codex", prompt: "hi",
                              agent_args: args, workspace_mode: "read_only")
      assert_equal ["-s", "read-only", "--", "hi"], cmd.last(4), "expected unconditional read-only pin for #{args.inspect}"
    end
    assert_equal(
      ["codex", "exec", "--sandbox", "danger-full-access", "-s", "read-only", "--", "hi"],
      reg.build_command(agent_type: "codex", agent_bin: "codex", prompt: "hi",
                        agent_args: "--sandbox danger-full-access", workspace_mode: "read_only")
    )
    # Write mode still honors a user-supplied sandbox override as last flag.
    assert_equal(
      ["codex", "exec", "-s", "danger-full-access", "--", "hi"],
      reg.build_command(agent_type: "codex", agent_bin: "codex", prompt: "hi",
                        agent_args: "-s danger-full-access", workspace_mode: "worktree_write")
    )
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

  def test_agent_registry_validation_rejects_expanded_dangerous_flags
    reg = AuditManager::AgentRegistry
    dangerous = [
      "--allow-dangerously-skip-permissions",
      "--full-auto",
      "--no-sandbox",
      "--skip-permissions",
      "--bypass-sandbox",
      "--auto-approve",
      "--trust",
      "-c model_permissions=full",
      "-cmodel_permissions=full",
      "-c=model_permissions=full",
      "-vcmodel_permissions=full",
      "--config /tmp/evil.toml",
      "--config=/tmp/evil.toml",
      "-a never",
      "-anever",
      "-a=never",
      "-vanever",
      "--ask-for-approval never",
      "--ask-for-approval=never",
      "--approval-policy never",
      "--approval-policy=never",
      "--allowedTools Bash",
      "--allowedTools=Bash",
      "--allowed-tools Bash",
      "--allowed-tools=Bash",
      "--settings /tmp/evil.json",
      "--settings=/tmp/evil.json",
      "--permission-prompt-tool custom"
    ]
    dangerous.each do |args|
      err = assert_raises(AuditManager::ValidationError, "expected rejection of #{args}") do
        reg.validate_agent_args!(args)
      end
      assert_includes err.message, "sandbox/approval override flag", "unexpected error for #{args}: #{err.message}"
    end

    # Legitimate flags and attached short values containing c/a/s/y must still pass.
    ["--model m1", "-m claude-sonnet-4-6", "-mac", "-mcfoo", "--max-turns 5", "--verbose", "--include-directories /tmp/reports"].each do |args|
      assert_silent { reg.validate_agent_args!(args) }
    end
  end

  def test_agent_registry_validation_normalizes_long_flag_spellings
    reg = AuditManager::AgentRegistry
    dangerous = [
      "--FULL-AUTO", "--full_auto", "--permission_mode plan", "--allowed_tools Bash",
      "--approval_mode default", "--allowedTools=x", "--allowedtools=x",
      "--conf /tmp/x.toml", "--c foo", "-full-auto", "---full-auto",
      "--bypass-approvals-and-sandbox", "--trust-all", "--skip-trust",
      "--dangerously-bypass-hook-trust"
    ]
    dangerous.each do |args|
      err = assert_raises(AuditManager::ValidationError, "expected rejection of #{args}") do
        reg.validate_agent_args!(args)
      end
      assert_includes err.message, "sandbox/approval override flag", "unexpected error for #{args}: #{err.message}"
    end
    ["--model m1", "--max-turns 5", "--verbose", "--include-directories /tmp/reports"].each do |args|
      assert_silent { reg.validate_agent_args!(args) }
    end
  end

  def test_agent_registry_validation_per_agent_short_flags
    reg = AuditManager::AgentRegistry
    %w[claude agy opencode].each { |type| assert_silent { reg.validate_agent_args!("-c", agent_type: type) } }
    %w[codex gemini custom].each do |type|
      assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!("-c", agent_type: type) }
    end
    assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!("-c") }

    %w[claude agy opencode gemini].each { |type| assert_silent { reg.validate_agent_args!("-a", agent_type: type) } }
    %w[codex custom].each do |type|
      assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!("-a", agent_type: type) }
    end

    %w[gemini opencode].each { |type| assert_silent { reg.validate_agent_args!("-s", agent_type: type) } }
    %w[codex claude agy custom].each do |type|
      assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!("-s", agent_type: type) }
    end
    assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!("-sy", agent_type: "gemini") }
    assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!("-y", agent_type: "gemini") }

    assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!("-p profile", agent_type: "codex") }
    assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!("--profile prod", agent_type: "codex") }
    assert_silent { reg.validate_agent_args!("-p", agent_type: "claude") }

    %w[agy claude codex opencode gemini custom].each do |type|
      assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!("-C", agent_type: type) }
    end
  end

  def test_agent_registry_validation_per_agent_equals_attached_short_values
    reg = AuditManager::AgentRegistry
    {
      "-c=model_permissions=full" => %w[codex gemini custom],
      "-p=danger-full-auto" => %w[codex],
      "-s=danger-full-access" => %w[codex claude agy custom]
    }.each do |args, rejected_types|
      AuditManager::AgentRegistry::ALLOWED_IDS.each do |type|
        err = begin
          reg.validate_agent_args!(args, agent_type: type)
          nil
        rescue AuditManager::ValidationError => e
          e
        end
        if rejected_types.include?(type)
          refute_nil err, "expected rejection of #{args} for #{type}"
          assert_includes err.message, "'#{args.split("=", 2).first}'"
        else
          assert_nil err, "expected #{args} to be allowed for #{type}: #{err&.message}"
        end
      end
    end
  end

  def test_agent_registry_validation_reports_specific_offending_flag
    reg = AuditManager::AgentRegistry
    [
      ["-vC/tmp/evil", "-C", "directory override flag"],
      ["-vcmodel_permissions=full", "-c", "sandbox/approval override flag"],
      ["-vsdanger", "-s", "sandbox/approval override flag"],
      ["-p=danger-full-auto", "-p", "sandbox/approval override flag"]
    ].each do |args, expected_flag, kind|
      err = assert_raises(AuditManager::ValidationError) { reg.validate_agent_args!(args, agent_type: "codex") }
      assert_includes err.message, kind
      assert_includes err.message, "'#{expected_flag}'"
      refute_includes err.message, "'#{args}'"
    end
  end

  def test_agent_registry_build_command_read_only_isolation_flags
    reg = AuditManager::AgentRegistry
    assert_equal(
      ["agy", "--disable-slash-commands", "--settings", '{"permissions":{"deny":["write_file(*)"]}}', "-p=hi"],
      reg.build_command(agent_type: "agy", agent_bin: "agy", prompt: "hi", workspace_mode: "read_only")
    )
    assert_equal(
      ["claude", "--permission-mode", "dontAsk", "-p", "--", "hi"],
      reg.build_command(agent_type: "claude", agent_bin: "claude", prompt: "hi", workspace_mode: "read_only")
    )
    assert_equal(
      ["gemini", "--approval-mode", "default", "-p", "hi"],
      reg.build_command(agent_type: "gemini", agent_bin: "gemini", prompt: "hi", workspace_mode: "read_only")
    )
    assert_equal(
      ["claude", "--model", "m", "--verbose", "--permission-mode", "dontAsk", "-p", "--", "hi"],
      reg.build_command(agent_type: "claude", agent_bin: "claude", prompt: "hi", agent_model: "m",
                        agent_args: "--verbose", workspace_mode: "read_only")
    )
  end
end

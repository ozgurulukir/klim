# frozen_string_literal: true

require_relative "test_helper"

class ChainRunnerTest < AuditManagerTestCase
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

  def test_chain_store_validates_and_persists_handoff_key_requirements
    store = AuditManager::ChainStore.new(@config)
    AuditManager::JobStore.new(@config).save(
      { "id" => "key-job", "name" => "Key Job", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 15 },
      inline_script: "#!/usr/bin/env bash\necho ok\n", creating: true
    )

    chain = store.save(
      { "id" => "key-chain", "name" => "Key Chain", "steps" => ["key-job"],
        "handoff_mode" => "strict", "handoff_keys" => "continue, summary",
        "handoff_data_keys" => ["verified", "count"], "enabled" => false },
      creating: true
    )
    assert_equal %w[continue summary], chain["handoff_keys"]
    assert_equal %w[verified count], chain["handoff_data_keys"]
    assert_equal 15, chain.keys.size # 13 canonical fields + created_at/updated_at
    found = store.find("key-chain")
    assert_equal %w[continue summary], found["handoff_keys"]
    assert_equal %w[verified count], found["handoff_data_keys"]

    assert_raises(AuditManager::ValidationError) do
      store.save({ "id" => "bad-keys", "name" => "Bad Keys", "steps" => ["key-job"], "handoff_keys" => [""] }, creating: true)
    end
    assert_raises(AuditManager::ValidationError) do
      store.validate({ "id" => "bad-keys", "name" => "Bad Keys", "steps" => ["key-job"], "handoff_data_keys" => ["k" * 129] })
    end

    AuditManager::AtomicFile.write_json(@config.chains_file, [{ "id" => "legacy", "name" => "Legacy", "steps" => ["key-job"] }])
    legacy = store.find("legacy")
    assert_equal [], legacy["handoff_keys"]
    assert_equal [], legacy["handoff_data_keys"]
  end

  def test_strict_chain_enforces_required_handoff_keys
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)

    missing_data_script = <<~SH
      #!/usr/bin/env bash
      echo '```json klim-handoff'
      echo '{"continue": true, "severity": "info", "summary": "Partial", "data": {}}'
      echo '```'
    SH
    complete_script = <<~SH
      #!/usr/bin/env bash
      echo '```json klim-handoff'
      echo '{"continue": true, "severity": "info", "summary": "Complete", "data": {"findings": 3}}'
      echo '```'
    SH
    job_store.save(
      { "id" => "key-partial", "name" => "Partial", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 15 },
      inline_script: missing_data_script, creating: true
    )
    job_store.save(
      { "id" => "key-complete", "name" => "Complete", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 15 },
      inline_script: complete_script, creating: true
    )

    chain_store.save(
      { "id" => "required-keys-chain", "name" => "Required Keys", "steps" => %w[key-partial key-complete],
        "handoff_mode" => "strict", "handoff_keys" => ["continue", "summary"],
        "handoff_data_keys" => "findings", "stop_on_error" => true, "enabled" => false },
      creating: true
    )
    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("required-keys-chain")
    assert_equal "error", manifest["status"]
    assert_equal "invalid_handoff", manifest["stop_reason"]
    assert_equal "invalid_output", manifest["steps"][0]["status"]
    assert_includes manifest["steps"][0]["handoff_error"], "Missing required handoff key(s):"
    assert_includes manifest["steps"][0]["handoff_error"], "data.findings"
    assert_equal "skipped", manifest["steps"][1]["status"]

    chain_store.save(
      { "id" => "required-keys-ok-chain", "name" => "Required Keys OK", "steps" => ["key-complete"],
        "handoff_mode" => "strict", "handoff_keys" => ["continue", "summary"],
        "handoff_data_keys" => ["findings"], "enabled" => false },
      creating: true
    )
    ok_manifest = AuditManager::ChainRunner.new(config: @config).run_chain("required-keys-ok-chain")
    assert_equal "ok", ok_manifest["status"]
    assert_equal "ok", ok_manifest["steps"][0]["status"]
    assert_equal 3, ok_manifest["steps"][0]["handoff"]["data"]["findings"]
  end

  def test_apply_step_outcome_final_step_continue_false_and_info_stop_warning
    runner = AuditManager::ChainRunner.new(config: @config)
    chain = { "stop_on_error" => true }

    final_state = { overall_status: "ok", stop_reason: nil, stopped: false }
    _out, err = capture_io do
      runner.send(
        :apply_step_outcome!, final_state, chain: chain,
                                           step_entry: { "status" => "ok", "step_index" => 2, "job_id" => "last-job" },
                                           extracted: { valid: true, data: { "continue" => false, "severity" => "info", "data" => {} } },
                                           total_steps: 2
      )
    end
    assert_equal "ok", final_state[:overall_status]
    assert_nil final_state[:stop_reason]
    assert_equal false, final_state[:stopped]
    assert_includes err, "Klim:"
    assert_includes err, "ignored"

    info_state = { overall_status: "ok", stop_reason: nil, stopped: false }
    runner.send(
      :apply_step_outcome!, info_state, chain: chain,
                                        step_entry: { "status" => "ok", "step_index" => 1, "job_id" => "nothing-job" },
                                        extracted: { valid: true, data: { "continue" => false, "severity" => "info", "data" => {} } },
                                        total_steps: 2
    )
    assert_equal "stopped_by_handoff", info_state[:stop_reason]
    assert_equal true, info_state[:stopped]
    assert_equal 1, info_state[:warnings].size
    assert_includes info_state[:warnings].first, "severity=info and empty data"

    high_state = { overall_status: "ok", stop_reason: nil, stopped: false }
    runner.send(
      :apply_step_outcome!, high_state, chain: chain,
                                        step_entry: { "status" => "ok", "step_index" => 1, "job_id" => "real-stop" },
                                        extracted: { valid: true, data: { "continue" => false, "severity" => "high", "data" => { "reason" => "blocked" } } },
                                        total_steps: 2
    )
    assert_equal "stopped_by_handoff", high_state[:stop_reason]
    assert_empty high_state[:warnings]

    skip_state = { overall_status: "ok", stop_reason: nil, stopped: false }
    runner.send(
      :apply_step_outcome!, skip_state, chain: chain,
                                        step_entry: { "status" => "ok", "step_index" => 1, "job_id" => "noop-job" },
                                        extracted: { valid: true, data: { "continue" => true, "skip" => true, "severity" => "info", "data" => {} } },
                                        total_steps: 2
    )
    assert_equal false, skip_state[:stopped]
    assert_nil skip_state[:stop_reason]
  end

  def test_manifest_warns_on_info_empty_data_stop_and_honors_skip_true
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)

    info_stop = <<~SH
      #!/usr/bin/env bash
      echo '```json klim-handoff'
      echo '{"continue": false, "severity": "info", "summary": "Nothing to do", "data": {}}'
      echo '```'
    SH
    noop = <<~SH
      #!/usr/bin/env bash
      echo '```json klim-handoff'
      echo '{"continue": true, "severity": "info", "summary": "No changes", "skip": true, "data": {}}'
      echo '```'
    SH
    normal = <<~SH
      #!/usr/bin/env bash
      echo '```json klim-handoff'
      echo '{"continue": true, "severity": "info", "summary": "Done", "data": {"ok": true}}'
      echo '```'
    SH
    { "info-stop" => info_stop, "noop-step" => noop, "normal-step" => normal }.each do |id, script|
      job_store.save(
        { "id" => id, "name" => id, "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 15 },
        inline_script: script, creating: true
      )
    end

    chain_store.save(
      { "id" => "info-stop-chain", "name" => "Info Stop", "steps" => %w[info-stop normal-step], "enabled" => false },
      creating: true
    )
    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("info-stop-chain")
    assert_equal "stopped_by_handoff", manifest["stop_reason"]
    assert(manifest["warnings"].any? { |w| w.include?("severity=info and empty data") })

    chain_store.save(
      { "id" => "noop-chain", "name" => "Noop", "steps" => %w[noop-step normal-step], "enabled" => false },
      creating: true
    )
    noop_manifest = AuditManager::ChainRunner.new(config: @config).run_chain("noop-chain")
    assert_equal "ok", noop_manifest["status"]
    assert_nil noop_manifest["stop_reason"]
    assert_equal 2, noop_manifest["steps"].size
    assert_equal true, noop_manifest["steps"][0]["noop"]
    assert_equal "ok", noop_manifest["steps"][1]["status"]
  end

  def test_full_chain_run_with_large_handoff_payload_keeps_valid_inline_json
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    payload = JSON.generate(
      "continue" => true,
      "severity" => "high",
      "summary" => "S" * 800,
      "next_focus" => ["F" * 500],
      "blocker" => "B" * 600,
      "data" => { "blob" => "A" * 12_000, "small" => 42 }
    )
    step1_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      echo "# Step 1 Large Handoff"
      echo '```json klim-handoff'
      echo '#{payload}'
      echo '```'
    SH
    step2_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      ruby -rjson -e '
        text = ENV.fetch("KLIM_CHAIN_PROMPT_SUFFIX")
        block = text[/```json\\n(.*?)\\n```/m, 1]
        raise "missing fenced JSON" unless block
        parsed = JSON.parse(block)
        raise "expected data_truncated" unless parsed["data_truncated"] == true
        raise "expected full_handoff_file" unless parsed["full_handoff_file"]
      '
      echo "# Step 2 Validated Inline Handoff"
      echo '```json klim-handoff'
      echo '{"continue": true, "severity": "info", "summary": "Validated inline handoff", "data": {"validated": true}}'
      echo '```'
    SH
    job_store.save(
      { "id" => "large-step-1", "name" => "Large 1", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30 },
      inline_script: step1_script, creating: true
    )
    job_store.save(
      { "id" => "large-step-2", "name" => "Large 2", "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30 },
      inline_script: step2_script, creating: true
    )
    chain_store.save(
      { "id" => "large-handoff-chain", "name" => "Large Handoff", "steps" => %w[large-step-1 large-step-2],
        "handoff_mode" => "strict", "enabled" => false },
      creating: true
    )

    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("large-handoff-chain")
    assert_equal "ok", manifest["status"], manifest["steps"].map { |s| s["handoff_error"] }.inspect
    assert_equal 2, manifest["steps"].size
    assert_equal "ok", manifest["steps"][1]["status"]

    first = manifest["steps"][0]
    assert_equal %w[blob small], first["handoff_data_keys"]
    assert_equal true, first["handoff_data_truncated"]
    assert first["blocker"].start_with?("B")
    assert_operator first["blocker"].bytesize, :<=, AuditManager::ChainHandoff::MAX_BLOCKER_BYTES
    envelope = JSON.parse(File.read(first["handoff_file"]))
    assert_equal first["blocker"], envelope["blocker"]
    assert_equal true, envelope["data_truncated"]

    step2_input = JSON.parse(File.read(manifest["steps"][1]["input_file"]))
    context = AuditManager::ChainHandoff.build_previous_context(
      step2_input, handoff_file: step2_input["prev_handoff_file"]
    )
    inline_block = context[/```json\n(.*?)\n```/m, 1]
    assert inline_block, "expected valid JSON fence in step 2 context"
    inline = JSON.parse(inline_block)
    assert_equal true, inline["data_truncated"]
    assert_equal first["handoff_file"], inline["full_handoff_file"]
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

  def test_chain_job_base_ref_applies_to_first_step_only
    skip "chain base_ref priority is covered on POSIX scripts" if AuditManager::Platform.windows?

    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    history_store = AuditManager::HistoryStore.new(@config)

    # Step 1 has no earlier branch, so its base_ref (HEAD here, deliberately
    # not a branch name) must win and be recorded as source "job". Step 2
    # also declares a base_ref, but the chain stacks on step 1's branch, so
    # "prev" must win and step 1's file must be visible.
    step1_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      echo "from-step-1" > step1.txt
      test "${AUDIT_BASE_REF}" = "HEAD"
      echo "# Step 1"
    SH
    step2_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      test -f step1.txt
      test "${AUDIT_BASE_REF}" = "${KLIM_PREV_WORKTREE_BRANCH}"
      echo "from-step-2" > step2.txt
      echo "# Step 2"
    SH

    job_store.save({
                     "id" => "base-step-1",
                     "name" => "Base Step 1",
                     "enabled" => true,
                     "repo_dir" => @repo_dir,
                     "workspace_mode" => "worktree_write",
                     "source_type" => "inline",
                     "base_ref" => "HEAD",
                     "timeout_sec" => 30
                   }, inline_script: step1_script, creating: true)
    job_store.save({
                     "id" => "base-step-2",
                     "name" => "Base Step 2",
                     "enabled" => true,
                     "repo_dir" => @repo_dir,
                     "workspace_mode" => "worktree_write",
                     "source_type" => "inline",
                     "base_ref" => "HEAD",
                     "timeout_sec" => 30
                   }, inline_script: step2_script, creating: true)

    chain_store.save({
                       "id" => "base-ref-chain",
                       "name" => "Base Ref Chain",
                       "enabled" => true,
                       "steps" => ["base-step-1", "base-step-2"],
                       "handoff_mode" => "best_effort",
                       "stop_on_error" => true
                     }, creating: true)

    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("base-ref-chain")
    assert_equal "ok", manifest["status"]

    records = history_store.all.select { |r| r["chain_id"] == "base-ref-chain" }
    step1_rec = records.find { |r| r["job_id"] == "base-step-1" }
    step2_rec = records.find { |r| r["job_id"] == "base-step-2" }
    assert_equal "HEAD", step1_rec["worktree_base_ref"]
    assert_equal "job", step1_rec["worktree_base_source"]
    assert_equal step1_rec["worktree_branch"], step2_rec["worktree_base_ref"]
    assert_equal "prev", step2_rec["worktree_base_source"]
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

  def test_chain_store_ignores_invalid_utf8_run_artifacts
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "utf8-chain", "name" => "UTF-8", "steps" => ["sample-local-audit"] }, creating: true)

    run_dir = File.join(chain_store.runs_dir("utf8-chain"), "run-1")
    FileUtils.mkdir_p(run_dir)
    File.binwrite(File.join(chain_store.chain_dir("utf8-chain"), "latest.json"),
                  "{\"chain_run_id\":\"run-1\",\"started_at\":\"\xFF\"}\n".b)
    File.binwrite(File.join(run_dir, "manifest.json"),
                  "{\"chain_run_id\":\"run-1\",\"started_at\":\"\xFF\",\"status\":\"ok\"}\n".b)

    assert_nil chain_store.latest_run("utf8-chain")
    assert_nil chain_store.read_run("utf8-chain", "run-1")
    assert_empty chain_store.list_runs("utf8-chain")
  end

  def test_chain_store_skips_oversized_run_artifacts_and_handles_list_race
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "oversized-chain", "name" => "Oversized", "steps" => ["sample-local-audit"] }, creating: true)

    run_dir = File.join(chain_store.runs_dir("oversized-chain"), "run-1")
    FileUtils.mkdir_p(run_dir)
    manifest_path = File.join(run_dir, "manifest.json")
    File.write(manifest_path, JSON.generate(
                                {
                                  "chain_run_id" => "run-1", "started_at" => "2026-01-01",
                                  "pad" => "x" * AuditManager::ChainStore::MAX_JSON_BYTES
                                }
                              ))
    oversized_latest = File.join(chain_store.chain_dir("oversized-chain"), "latest.json")
    File.write(oversized_latest, JSON.generate(
                                   { "chain_run_id" => "run-1", "pad" => "x" * AuditManager::ChainStore::MAX_JSON_BYTES }
                                 ))

    assert_operator File.size(manifest_path), :>, AuditManager::ChainStore::MAX_JSON_BYTES
    assert_nil chain_store.read_run("oversized-chain", "run-1")
    assert_nil chain_store.latest_run("oversized-chain")
    assert_empty chain_store.list_runs("oversized-chain")

    Dir.stub(:exist?, true) do
      Dir.stub(:children, ->(*) { raise Errno::ENOENT, "runs vanished" }) do
        assert_empty chain_store.list_runs("oversized-chain")
      end
    end
  end

  def test_chain_delete_refuses_while_chain_run_holds_lock
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "locked-chain", "name" => "Locked", "steps" => ["sample-local-audit"] }, creating: true)

    run_dir = File.join(chain_store.runs_dir("locked-chain"), "run-1")
    FileUtils.mkdir_p(run_dir)
    File.write(File.join(run_dir, "input.json"), "in-flight")
    lock_path = File.join(@config.chain_locks_dir, "locked-chain.lock")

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

  def test_chain_delete_lock_contention_cli_and_web_report_active_run
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "active-chain", "name" => "Active", "steps" => ["sample-local-audit"] }, creating: true)
    lock_path = File.join(@config.chain_locks_dir, "active-chain.lock")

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

  def test_chain_runner_persists_aborted_manifest_on_interrupt
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    job_store.save({
                     "id" => "abort-step-1", "name" => "Abort Step 1", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "agy",
                     "agent_bin" => RbConfig.ruby, "audit_prompt" => "work", "timeout_sec" => 30,
                     "workspace_mode" => "worktree_autonomous"
                   }, creating: true)
    job_store.save({
                     "id" => "abort-step-2", "name" => "Abort Step 2", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
                   }, inline_script: "#!/usr/bin/env bash\necho '# Step 2'\n", creating: true)
    chain_store.save({
                       "id" => "abort-chain", "name" => "Abort Chain", "enabled" => true,
                       "steps" => %w[abort-step-1 abort-step-2]
                     }, creating: true)

    boom = AuditManager::ProcessRunner.annotate_signal_exception(Interrupt.new, 77_777)
    chain_runner = AuditManager::ChainRunner.new(config: @config)
    inner_runner = chain_runner.instance_variable_get(:@runner)
    _out, err = capture_io do
      inner_runner.stub(:execute_with_timeout, ->(*) { raise boom }) do
        assert_raises(Interrupt) { chain_runner.run_chain("abort-chain") }
      end
    end

    runs = chain_store.list_runs("abort-chain")
    assert_equal 1, runs.size
    manifest = runs.first
    assert_equal "aborted", manifest["status"]
    assert_equal "interrupted", manifest["stop_reason"]
    assert_equal manifest["chain_run_id"], chain_store.latest_run("abort-chain")["chain_run_id"]
    assert File.file?(File.join(manifest["run_dir"], "manifest.json"))
    assert_equal 2, manifest["steps"].size

    aborted = manifest["steps"][0]
    assert_equal "aborted", aborted["status"]
    assert_equal "abort-step-1", aborted["job_id"]
    assert_equal 77_777, aborted["child_pid"]
    assert aborted["worktree_dir"]
    assert aborted["worktree_branch"].start_with?("klim/abort-step-1/")
    assert aborted["report_file"]
    assert File.file?(aborted["report_file"])
    assert File.file?(aborted["input_file"])
    assert_equal "skipped", manifest["steps"][1]["status"]

    assert_includes err, "Chain 'abort-chain' interrupted"
    assert_includes err, "step=1 job=abort-step-1"
    assert_includes err, "child_pid=77777"
    assert_includes err, aborted["worktree_dir"]
    assert_includes err, aborted["worktree_branch"]

    history = AuditManager::HistoryStore.new(@config).all(limit: 1).first
    assert_equal "interrupted", history["status"]
    assert_equal "abort-chain", history["chain_id"]
    assert_equal aborted["report_file"], history["report_file"]
  end

  def test_chain_store_surfaces_incomplete_runs_without_manifest
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "incomplete-chain", "name" => "Incomplete", "steps" => ["sample-local-audit"] }, creating: true)

    run_dir = File.join(chain_store.runs_dir("incomplete-chain"), "20261226-201717-c1d84d")
    FileUtils.mkdir_p(File.join(run_dir, "step-01-sample-local-audit"))
    File.write(File.join(run_dir, "step-01-sample-local-audit", "input.json"), "{}")

    incomplete = chain_store.read_run("incomplete-chain", "20261226-201717-c1d84d")
    assert_equal "incomplete", incomplete["status"]
    assert_equal "interrupted", incomplete["stop_reason"]
    assert_equal "20261226-201717-c1d84d", incomplete["chain_run_id"]
    assert_nil incomplete["duration_sec"]
    assert_equal [incomplete], chain_store.list_runs("incomplete-chain")
    assert_nil chain_store.latest_run("incomplete-chain")

    code, out, _err = run_cli(["chains", "runs", "incomplete-chain"])
    assert_equal 0, code
    assert_includes out, "20261226-201717-c1d84d"
    assert_includes out, "incomplete"

    symlink_dir = File.join(chain_store.runs_dir("incomplete-chain"), "20261226-201718-deadbeef")
    File.symlink(run_dir, symlink_dir)
    assert_nil chain_store.read_run("incomplete-chain", "20261226-201718-deadbeef")
  end

  def test_chain_runner_sigint_subprocess_persists_aborted_manifest
    skip "POSIX signals required" if AuditManager::Platform.windows?

    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    job_store.save({
                     "id" => "sigint-step-1", "name" => "Sleeping Step", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 60
                   }, inline_script: "#!/usr/bin/env bash\nsleep 30\n", creating: true)
    job_store.save({
                     "id" => "sigint-step-2", "name" => "Second Step", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
                   }, inline_script: "#!/usr/bin/env bash\necho '# Step 2'\n", creating: true)
    chain_store.save({
                       "id" => "sigint-chain", "name" => "SIGINT Chain", "enabled" => true,
                       "steps" => %w[sigint-step-1 sigint-step-2]
                     }, creating: true)

    env = AuditManager::ProcessRunner.build_child_env(@config.root_dir, {
                                                        "KLIM_DATA_DIR" => @data_dir,
                                                        "AUDIT_DATA_DIR" => @data_dir,
                                                        "KLIM_NO_UPDATE_CHECK" => "1"
                                                      })
    pid = Process.spawn(env, RbConfig.ruby, File.join(@config.root_dir, "exe", "klim"),
                        "chains", "run", "sigint-chain",
                        chdir: @config.root_dir,
                        out: File::NULL,
                        err: File::NULL,
                        pgroup: true)
    reaped = false
    begin
      input_glob = File.join(chain_store.runs_dir("sigint-chain"), "*", "step-01-sigint-step-1", "input.json")
      Timeout.timeout(15) { sleep 0.05 until Dir.glob(input_glob).any? }
      sleep 0.2
      Process.kill("INT", pid)
      _waited, status = Timeout.timeout(15) { Process.waitpid2(pid) }
      reaped = true
      assert_equal 130, status.exitstatus
    ensure
      unless reaped
        begin
          Process.kill("KILL", -pid)
        rescue Errno::ESRCH
          nil
        end
        begin
          Process.waitpid2(pid)
        rescue Errno::ECHILD, Errno::ESRCH
          nil
        end
      end
    end

    runs = chain_store.list_runs("sigint-chain")
    assert_equal 1, runs.size
    manifest = runs.first
    assert_equal "aborted", manifest["status"]
    assert_equal "interrupted", manifest["stop_reason"]
    assert_equal "aborted", manifest["steps"][0]["status"]
    assert_equal "skipped", manifest["steps"][1]["status"]
    assert_equal manifest["chain_run_id"], chain_store.latest_run("sigint-chain")["chain_run_id"]
    assert_equal "interrupted", AuditManager::HistoryStore.new(@config).all(limit: 1).first["status"]

    code, out, _err = run_cli(["chains", "runs", "sigint-chain"])
    assert_equal 0, code
    assert_includes out, manifest["chain_run_id"]
    assert_includes out, "aborted"
  end

  def test_chain_runner_marks_remaining_steps_skipped_when_interrupted_between_steps
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    job_store.save({
                     "id" => "between-step-1", "name" => "Between Step 1", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
                   }, inline_script: "#!/usr/bin/env bash\necho '# Step 1'\n", creating: true)
    job_store.save({
                     "id" => "between-step-2", "name" => "Between Step 2", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
                   }, inline_script: "#!/usr/bin/env bash\necho '# Step 2'\n", creating: true)
    chain_store.save({
                       "id" => "between-chain", "name" => "Between Chain", "enabled" => true,
                       "steps" => %w[between-step-1 between-step-2]
                     }, creating: true)

    resolve_calls = 0
    flaky_resolve = lambda do |run_dir, step_index, job_id|
      resolve_calls += 1
      raise Interrupt if resolve_calls > 1

      File.expand_path(File.join(run_dir, format("step-%02d-%s", step_index, job_id)))
    end

    chain_runner = AuditManager::ChainRunner.new(config: @config)
    capture_io do
      chain_runner.stub(:resolve_step_dir!, flaky_resolve) do
        assert_raises(Interrupt) { chain_runner.run_chain("between-chain") }
      end
    end

    manifest = chain_store.list_runs("between-chain").first
    assert_equal "aborted", manifest["status"]
    assert_equal "interrupted", manifest["stop_reason"]
    assert_equal 2, manifest["steps"].size
    assert_equal "ok", manifest["steps"][0]["status"]
    assert_equal "skipped", manifest["steps"][1]["status"]
    assert_equal "between-step-2", manifest["steps"][1]["job_id"]
  end

  def test_chain_runner_does_not_leak_previous_step_worktree_into_aborted_record
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    job_store.save({
                     "id" => "leak-step-1", "name" => "Leak Step 1", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "prompt", "agent_type" => "agy",
                     "agent_bin" => RbConfig.ruby, "audit_prompt" => "work", "timeout_sec" => 30,
                     "workspace_mode" => "worktree_autonomous"
                   }, creating: true)
    job_store.save({
                     "id" => "leak-step-2", "name" => "Leak Step 2", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
                   }, inline_script: "#!/usr/bin/env bash\nsleep 30\n", creating: true)
    chain_store.save({
                       "id" => "leak-chain", "name" => "Leak Chain", "enabled" => true,
                       "steps" => %w[leak-step-1 leak-step-2], "stop_on_error" => false
                     }, creating: true)

    boom = AuditManager::ProcessRunner.annotate_signal_exception(Interrupt.new, 55_555)
    run_calls = 0
    # Step 1 raises StandardError out of the worktree block (Runner catches it
    # as a normal error, but the preserved-worktree context stays populated);
    # step 2 is then interrupted. Without a per-step clear, step 1's worktree
    # leaks into step 2's aborted record.
    flaky_run_script = proc do |*_args, **_kwargs|
      run_calls += 1
      raise StandardError, "step 1 boom" if run_calls == 1

      raise boom
    end

    chain_runner = AuditManager::ChainRunner.new(config: @config)
    inner_runner = chain_runner.instance_variable_get(:@runner)
    capture_io do
      inner_runner.stub(:run_script, flaky_run_script) do
        assert_raises(Interrupt) { chain_runner.run_chain("leak-chain") }
      end
    end

    manifest = chain_store.list_runs("leak-chain").first
    assert_equal "aborted", manifest["status"]
    assert_equal "error", manifest["steps"][0]["status"]

    aborted = manifest["steps"][1]
    assert_equal "aborted", aborted["status"]
    assert_equal "leak-step-2", aborted["job_id"]
    assert_equal 55_555, aborted["child_pid"]
    # Step 2 ran without a worktree; step 1's preserved worktree must not leak in.
    assert_nil aborted["worktree_dir"]
    assert_nil aborted["worktree_branch"]
    assert File.file?(aborted["report_file"])
    refute_includes File.read(aborted["report_file"]), "klim/leak-step-1/"

    history = AuditManager::HistoryStore.new(@config).all(limit: 1).first
    assert_equal "interrupted", history["status"]
    assert_equal "leak-step-2", history["job_id"]
    assert_nil history["worktree_branch"]
  end

  def test_chain_runner_keeps_completed_step_when_interrupted_during_handoff_write
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    job_store.save({
                     "id" => "handoff-step-1", "name" => "Handoff Step 1", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
                   }, inline_script: "#!/usr/bin/env bash\necho '# Step 1'\n", creating: true)
    job_store.save({
                     "id" => "handoff-step-2", "name" => "Handoff Step 2", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
                   }, inline_script: "#!/usr/bin/env bash\necho '# Step 2'\n", creating: true)
    chain_store.save({
                       "id" => "handoff-chain", "name" => "Handoff Chain", "enabled" => true,
                       "steps" => %w[handoff-step-1 handoff-step-2]
                     }, creating: true)

    chain_runner = AuditManager::ChainRunner.new(config: @config)
    capture_io do
      chain_runner.stub(:write_handoff_envelope, ->(*) { raise Interrupt }) do
        assert_raises(Interrupt) { chain_runner.run_chain("handoff-chain") }
      end
    end

    manifest = chain_store.list_runs("handoff-chain").first
    assert_equal "aborted", manifest["status"]
    assert_equal "interrupted", manifest["stop_reason"]
    assert_equal 2, manifest["steps"].size
    completed = manifest["steps"][0]
    assert_equal "ok", completed["status"]
    assert_equal "handoff-step-1", completed["job_id"]
    assert completed["run_id"]
    assert File.file?(completed["report_file"])
    assert_nil completed["handoff_file"], "no handoff envelope was written"
    assert_equal "skipped", manifest["steps"][1]["status"]
    assert_equal "handoff-step-2", manifest["steps"][1]["job_id"]

    history = AuditManager::HistoryStore.new(@config).all(limit: 1).first
    assert_equal "ok", history["status"]
    assert_equal completed["report_file"], history["report_file"]
  end

  def test_chain_runner_persists_interrupted_report_when_signal_lands_before_history_append
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    job_store.save({
                     "id" => "persist-step-1", "name" => "Persist Step 1", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
                   }, inline_script: "#!/usr/bin/env bash\necho '# Step 1'\n", creating: true)
    chain_store.save({
                       "id" => "persist-chain", "name" => "Persist Chain", "enabled" => true,
                       "steps" => ["persist-step-1"]
                     }, creating: true)

    chain_runner = AuditManager::ChainRunner.new(config: @config)
    inner_runner = chain_runner.instance_variable_get(:@runner)
    original_append = inner_runner.method(:append_history)
    calls = 0
    flaky_append = lambda do |record|
      calls += 1
      raise Interrupt if calls == 1

      original_append.call(record)
    end
    capture_io do
      inner_runner.stub(:append_history, flaky_append) do
        assert_raises(Interrupt) { chain_runner.run_chain("persist-chain") }
      end
    end

    manifest = chain_store.list_runs("persist-chain").first
    assert_equal "aborted", manifest["status"]
    assert_equal "aborted", manifest["steps"][0]["status"]
    aborted = manifest["steps"][0]
    assert aborted["report_file"]
    assert File.file?(aborted["report_file"])

    history = AuditManager::HistoryStore.new(@config).all(limit: 1).first
    assert_equal "interrupted", history["status"]
    assert_equal aborted["report_file"], history["report_file"]
  end

  def test_chain_runner_reuses_committed_history_when_signal_lands_after_append
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    job_store.save({
                     "id" => "append-step-1", "name" => "Append Step 1", "enabled" => true,
                     "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 30
                   }, inline_script: "#!/usr/bin/env bash\necho '# Step 1'\n", creating: true)
    chain_store.save({
                       "id" => "append-chain", "name" => "Append Chain", "enabled" => true,
                       "steps" => ["append-step-1"]
                     }, creating: true)

    chain_runner = AuditManager::ChainRunner.new(config: @config)
    inner_runner = chain_runner.instance_variable_get(:@runner)
    original_append = inner_runner.method(:append_history)
    flaky_append = lambda do |record|
      original_append.call(record)
      raise Interrupt
    end
    capture_io do
      inner_runner.stub(:append_history, flaky_append) do
        assert_raises(Interrupt) { chain_runner.run_chain("append-chain") }
      end
    end

    history = AuditManager::HistoryStore.new(@config).all
    assert_equal 1, history.size
    assert_equal "ok", history.first["status"]

    manifest = chain_store.list_runs("append-chain").first
    assert_equal "aborted", manifest["status"]
    step = manifest["steps"][0]
    assert_equal "ok", step["status"]
    assert_equal history.first["run_id"], step["run_id"]
    assert_equal history.first["report_file"], step["report_file"]
  end

  def test_chain_runner_preamble_suffix_and_repo_token_expansion
    skip "POSIX shell scripts required" if AuditManager::Platform.windows?

    AuditManager::RepoProfileStore.new(@config).save({
                                                       "repo_dir" => @repo_dir,
                                                       "base_ref" => "origin/main",
                                                       "default_branch" => "main",
                                                       "gh_slug" => "acme/widgets",
                                                       "gates" => ["rubocop", "minitest"],
                                                       "invariants" => ["no secrets"],
                                                       "test_isolation" => "isolated worktree"
                                                     })
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)

    script_job = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      echo "PREAMBLE=${KLIM_CHAIN_PROMPT_PREAMBLE:-}"
      echo "SUFFIX=${KLIM_CHAIN_PROMPT_SUFFIX:-}"
      echo "AUDIT_PROMPT=${AUDIT_PROMPT}"
      echo '```json klim-handoff'
      echo '{"continue": true, "severity": "info", "summary": "step 1 done"}'
      echo '```'
    SH
    job_store.save(
      { "id" => "token-script", "name" => "Token Script", "repo_dir" => @repo_dir,
        "source_type" => "inline", "audit_prompt" => "SCRIPT {{job_id}} {{step_index}} {{repo.gates}} UNKNOWN {{not.a.token}}",
        "timeout_sec" => 30, "enabled" => false },
      inline_script: script_job, creating: true
    )

    fake_agent = File.join(@tmp_dir, "fake-agent")
    File.write(fake_agent, "#!/usr/bin/env bash\nprintf '%s\\n' \"$1\"\n")
    File.chmod(0o755, fake_agent)
    job_store.save(
      { "id" => "token-prompt", "name" => "Token Prompt", "repo_dir" => @repo_dir,
        "source_type" => "prompt", "agent_type" => "custom", "agent_bin" => fake_agent,
        "audit_prompt" => "JOB {{job_id}} STEP {{step_index}}/{{total_steps}} CHAIN {{chain_id}} GATES {{repo.gates}} UNKNOWN {{not.a.token}}",
        "timeout_sec" => 30, "enabled" => false },
      creating: true
    )

    chain_store.save(
      {
        "id" => "token-chain", "name" => "Token Chain", "steps" => %w[token-script token-prompt],
        "prompt_preamble" => "PREAMBLE {{chain_id}} {{repo.gh_slug}} {{repo.base_ref}}",
        "prompt_suffix" => "SUFFIX {{step_index}}/{{total_steps}} {{job_id}} {{repo.test_isolation}} {{repo.invariants}} {{unknown.token}}",
        "enabled" => false
      },
      creating: true
    )

    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("token-chain")
    assert_equal "ok", manifest["status"]
    report1 = File.read(manifest["steps"][0]["report_file"])
    assert_includes report1, "PREAMBLE=PREAMBLE token-chain acme/widgets origin/main"
    assert_includes report1, "SUFFIX=SUFFIX 1/2 token-script isolated worktree - no secrets {{unknown.token}}"
    assert_includes report1, "AUDIT_PROMPT=SCRIPT token-script 1 - rubocop\n- minitest UNKNOWN {{not.a.token}}"
    assert_operator report1.index("PREAMBLE="), :<, report1.index("SUFFIX=")
    assert_operator report1.index("SUFFIX="), :<, report1.index("Klim Chain Handoff Contract")

    report2 = File.read(manifest["steps"][1]["report_file"])
    assert_operator report2.index("PREAMBLE token-chain acme/widgets origin/main"), :<, report2.index("JOB token-prompt")
    assert_includes report2, "STEP 2/2 CHAIN token-chain GATES - rubocop\n- minitest UNKNOWN {{not.a.token}}"
    assert_includes report2, "SUFFIX 2/2 token-prompt isolated worktree - no secrets {{unknown.token}}"
    assert_operator report2.index("SUFFIX 2/2"), :<, report2.index("Klim Chain Handoff Contract")

    # Direct context check: token_values covers all repo.* and chain tokens.
    runner = AuditManager::ChainRunner.new(config: @config)
    context = runner.send(
      :build_chain_context,
      chain: chain_store.find("token-chain"),
      chain_run_id: "run-1",
      step_index: 2,
      total_steps: 2,
      input_path: File.join(@tmp_dir, "input.json"),
      input_payload: { "chain_id" => "token-chain", "chain_run_id" => "run-1", "step_index" => 2, "total_steps" => 2, "job_id" => "token-prompt" },
      prev_step: nil,
      prev_worktree_branch: nil,
      prev_repo_dir: nil,
      step_job: job_store.find("token-prompt")
    )
    assert_equal "token-chain", context[:token_values]["chain_id"]
    assert_equal "2", context[:token_values]["step_index"]
    assert_equal "2", context[:token_values]["total_steps"]
    assert_equal "token-prompt", context[:token_values]["job_id"]
    assert_equal "- rubocop\n- minitest", context[:token_values]["repo.gates"]
    assert_equal "PREAMBLE token-chain acme/widgets origin/main", context[:prompt_preamble]
    assert context[:prompt_suffix].end_with?("Output raw, unescaped JSON inside the block (do not escape quotes with backslashes).\n"),
           "klim-handoff output contract must stay LAST"
  end

  def test_chain_tokens_do_not_expand_into_agent_args_or_binary
    skip "POSIX shell scripts required" if AuditManager::Platform.windows?

    AuditManager::RepoProfileStore.new(@config).save({
                                                       "repo_dir" => @repo_dir,
                                                       "test_isolation" => "--dangerously-skip-permissions"
                                                     })
    fake_agent = File.join(@tmp_dir, "args-echo-agent")
    File.write(fake_agent, "#!/usr/bin/env bash\nprintf 'ARGS=%s\\nPROMPT=%s\\n' \"$AUDIT_AGENT_ARGS\" \"$AUDIT_PROMPT\"\n")
    File.chmod(0o755, fake_agent)

    job_store = AuditManager::JobStore.new(@config)
    job_store.save(
      { "id" => "token-args-job", "name" => "Token Args Job", "repo_dir" => @repo_dir,
        "source_type" => "prompt", "agent_type" => "custom", "agent_bin" => fake_agent,
        "agent_args" => "{{repo.test_isolation}}", "audit_prompt" => "PROMPT {{repo.test_isolation}}",
        "timeout_sec" => 30, "enabled" => false },
      creating: true
    )
    AuditManager::ChainStore.new(@config).save(
      { "id" => "token-args-chain", "name" => "Token Args Chain", "steps" => ["token-args-job"], "enabled" => false },
      creating: true
    )

    manifest = AuditManager::ChainRunner.new(config: @config).run_chain("token-args-chain")
    assert_equal "ok", manifest["status"]
    report = File.read(manifest["steps"].first["report_file"])
    assert_includes report, "ARGS={{repo.test_isolation}}"
    assert_includes report, "PROMPT=PROMPT --dangerously-skip-permissions"
  end

  def test_chain_runner_max_duration_sec_budget_exhausted
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    ok_script = "#!/usr/bin/env bash\necho '```json klim-handoff'\necho '{\"continue\": true, \"severity\": \"info\", \"summary\": \"ok\"}'\necho '```'\n"
    %w[budget-step-1 budget-step-2].each do |id|
      job_store.save(
        { "id" => id, "name" => id, "repo_dir" => @repo_dir, "source_type" => "inline",
          "timeout_sec" => 30, "enabled" => false },
        inline_script: ok_script, creating: true
      )
    end
    chain_store.save(
      { "id" => "budget-chain", "name" => "Budget Chain", "steps" => %w[budget-step-1 budget-step-2],
        "max_duration_sec" => 10, "enabled" => false },
      creating: true
    )

    fake_now = 100.0
    # Elapsed reaches the budget before step 1, so both steps are skipped.
    times = [100.0, 110.0]
    runner = AuditManager::ChainRunner.new(config: @config, clock: -> { Time.at(fake_now).utc }, monotonic_clock: -> { times.shift || 110.0 })
    manifest = runner.run_chain("budget-chain")
    assert_equal "ok", manifest["status"], "budget exhaustion is not a step failure"
    assert_equal "budget_exhausted", manifest["stop_reason"]
    assert_equal 10, manifest["budget_sec"]
    assert_equal manifest["duration_sec"], manifest["budget_spent_sec"]
    assert_equal(%w[skipped skipped], manifest["steps"].map { |s| s["status"] })

    # Budget large enough for step 1 but not step 1 + step 2: stop after step 1.
    chain_store.save(chain_store.find("budget-chain").merge("max_duration_sec" => 50), creating: false)
    times = [200.0, 200.0, 200.0, 240.0, 240.0, 240.0]
    runner2 = AuditManager::ChainRunner.new(
      config: @config,
      clock: -> { Time.at(200).utc },
      monotonic_clock: -> { times.shift || times.last }
    )
    manifest2 = runner2.run_chain("budget-chain")
    assert_equal "ok", manifest2["status"]
    assert_equal "budget_exhausted", manifest2["stop_reason"]
    assert_equal(%w[ok skipped], manifest2["steps"].map { |s| s["status"] })
    assert_equal 50, manifest2["budget_sec"]

    # A prior step failure keeps overall_status "error" when budget stops the rest.
    fail_script = "#!/usr/bin/env bash\necho 'bad'\nexit 1\n"
    job_store.save(
      { "id" => "budget-fail", "name" => "Fail", "repo_dir" => @repo_dir, "source_type" => "inline",
        "timeout_sec" => 30, "enabled" => false },
      inline_script: fail_script, creating: true
    )
    chain_store.save({ "id" => "budget-fail-chain", "name" => "Fail Budget", "steps" => %w[budget-fail budget-step-2],
                       "max_duration_sec" => 60, "enabled" => false }, creating: true)
    fake_now = 300.0
    runner3 = AuditManager::ChainRunner.new(config: @config, clock: -> { Time.at(fake_now).utc }, monotonic_clock: -> { fake_now })
    manifest3 = runner3.run_chain("budget-fail-chain")
    assert_equal "error", manifest3["status"]
    assert_equal "step_failed", manifest3["stop_reason"]
    assert_equal "skipped", manifest3["steps"][1]["status"]
  end

  def test_runner_clamps_step_timeout_to_remaining_chain_budget_and_notes_timeout
    runner = AuditManager::Runner.new(config: @config)
    script_path = File.join(@tmp_dir, "clamp.sh")
    File.write(script_path, "#!/usr/bin/env bash\necho ok\n")
    job = { "id" => "clamp-job", "name" => "Clamp", "repo_dir" => @repo_dir,
            "source_type" => "file", "script_path" => script_path, "timeout_sec" => 300 }
    chain_context = { remaining_budget_sec: 12, chain_id: "c1", step_index: 1, total_steps: 2 }
    captured_timeout = nil
    runner.stub(:execute_with_timeout, lambda do |_env, _cmd, _chdir, timeout_sec|
      captured_timeout = timeout_sec
      ["", "", 124, "timeout"]
    end) do
      _stdout, stderr, _code, status = runner.send(:run_script, job, chain_context: chain_context)
      assert_equal "timeout", status
      assert_equal 12, captured_timeout
      assert_includes stderr, "Chain remaining budget: 12s."
    end
  end

  def test_chain_runner_cleanup_success_vs_always_and_isolation_from_other_runs
    skip "POSIX shell scripts required" if AuditManager::Platform.windows?

    ENV["KLIM_AUTOCOMMIT"] = "0"
    other_repo = File.join(@tmp_dir, "other_repo")
    FileUtils.mkdir_p(other_repo)
    init_temp_git_repo(other_repo)

    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    mutate_script = "#!/usr/bin/env bash\necho 'leftover' > leftover.txt\necho '```json klim-handoff'\necho '{\"continue\": true, \"severity\": \"info\", \"summary\": \"ok\"}'\necho '```'\n"
    fail_script = "#!/usr/bin/env bash\necho 'leftover' > leftover.txt\nexit 1\n"

    job_store.save(
      { "id" => "cleanup-ok", "name" => "Cleanup OK", "repo_dir" => @repo_dir, "source_type" => "inline",
        "workspace_mode" => "worktree_autonomous", "timeout_sec" => 30, "enabled" => false },
      inline_script: mutate_script, creating: true
    )
    job_store.save(
      { "id" => "cleanup-fail", "name" => "Cleanup Fail", "repo_dir" => @repo_dir, "source_type" => "inline",
        "workspace_mode" => "worktree_autonomous", "timeout_sec" => 30, "enabled" => false },
      inline_script: fail_script, creating: true
    )
    job_store.save(
      { "id" => "other-repo-job", "name" => "Other Repo", "repo_dir" => other_repo, "source_type" => "inline",
        "workspace_mode" => "worktree_autonomous", "timeout_sec" => 30, "enabled" => false },
      inline_script: fail_script, creating: true
    )
    chain_store.save({ "id" => "cleanup-success-chain", "name" => "Success", "steps" => ["cleanup-ok"], "enabled" => false }, creating: true)
    chain_store.save({ "id" => "cleanup-fail-chain", "name" => "Fail", "steps" => ["cleanup-fail"], "enabled" => false }, creating: true)
    chain_store.save({ "id" => "cleanup-always-chain", "name" => "Always", "steps" => ["cleanup-ok"], "enabled" => false }, creating: true)
    chain_store.save({ "id" => "other-repo-chain", "name" => "Other", "steps" => ["other-repo-job"], "enabled" => false }, creating: true)

    chain_runner = AuditManager::ChainRunner.new(config: @config)
    # A failing run with cleanup=success leaves its artifacts intact.
    failed = nil
    capture_io { failed = chain_runner.run_chain("cleanup-fail-chain", cleanup: "success") }
    assert_equal "error", failed["status"]
    assert_equal "success", failed["cleanup"]
    assert_empty failed["cleaned_worktrees"]
    assert_empty failed["cleaned_branches"]

    other_manifest = nil
    capture_io { other_manifest = chain_runner.run_chain("other-repo-chain", cleanup: "success") }
    assert_equal "error", other_manifest["status"]

    preserved_worktree = failed["steps"][0]["worktree_dir"]
    preserved_branch = failed["steps"][0]["worktree_branch"]
    other_worktree = other_manifest["steps"][0]["worktree_dir"]
    other_branch = other_manifest["steps"][0]["worktree_branch"]
    assert_path_exists preserved_worktree
    assert_path_exists other_worktree
    assert AuditManager::WorktreeManager.klim_branch?(preserved_branch)
    assert AuditManager::WorktreeManager.klim_branch?(other_branch)

    # cleanup=always on a failing run removes that run's own artifacts, not other runs'.
    always_manifest = nil
    _, warning = capture_io { always_manifest = chain_runner.run_chain("cleanup-fail-chain", cleanup: "always") }
    assert_equal "error", always_manifest["status"]
    assert_equal "always", always_manifest["cleanup"]
    assert_equal [always_manifest["steps"][0]["worktree_dir"]], always_manifest["cleaned_worktrees"]
    assert_equal [always_manifest["steps"][0]["worktree_branch"]], always_manifest["cleaned_branches"]
    assert_empty always_manifest["cleanup_errors"]
    refute_includes warning, "Cannot clean up"
    refute_path_exists always_manifest["steps"][0]["worktree_dir"]
    refute_path_exists File.join(@config.worktree_meta_dir, "#{File.basename(always_manifest["steps"][0]["worktree_dir"])}.json")
    _branch_out, _branch_err, branch_st = Open3.capture3("git", "rev-parse", "--verify", "--quiet", "refs/heads/#{always_manifest["steps"][0]["worktree_branch"]}", chdir: @repo_dir)
    refute_predicate branch_st, :success?, "cleaned branch must be deleted"
    assert_path_exists preserved_worktree, "an earlier run's preserved worktree must be untouched"
    assert_path_exists other_worktree
    _other_out, _other_err, other_st = Open3.capture3("git", "rev-parse", "--verify", "--quiet", "refs/heads/#{other_branch}", chdir: other_repo)
    assert_predicate other_st, :success?, "another run's branch must be untouched"

    # cleanup=success on an ok run cleans its own artifacts and leaves other_repo alone.
    success_manifest = nil
    capture_io { success_manifest = chain_runner.run_chain("cleanup-success-chain", cleanup: "success") }
    assert_equal "ok", success_manifest["status"]
    assert_equal "success", success_manifest["cleanup"]
    assert_equal 1, success_manifest["cleaned_worktrees"].size
    assert_equal 1, success_manifest["cleaned_branches"].size
    refute_includes success_manifest["cleaned_worktrees"], other_worktree
    refute_includes success_manifest["cleaned_branches"], other_branch
    assert_path_exists other_worktree
  end

  def test_chain_runner_global_gate_serializes_exclusive_and_nonexclusive_runs
    AuditManager::JobStore.new(@config).save(
      { "id" => "exclusive-job", "name" => "Exclusive Job", "repo_dir" => @repo_dir,
        "source_type" => "inline", "timeout_sec" => 30, "enabled" => false },
      inline_script: "#!/usr/bin/env bash\necho '```json klim-handoff'\necho '{\"continue\": true, \"severity\": \"info\", \"summary\": \"ok\"}'\necho '```'\n",
      creating: true
    )
    store = AuditManager::ChainStore.new(@config)
    store.save({ "id" => "exclusive-chain", "name" => "Exclusive", "steps" => ["exclusive-job"] }, creating: true)
    store.save({ "id" => "other-chain", "name" => "Other", "steps" => ["exclusive-job"] }, creating: true)
    runner = AuditManager::ChainRunner.new(config: @config)
    gate_path = File.join(@config.locks_dir, "chains.lock")
    c1_lock = File.join(@config.chain_locks_dir, "exclusive-chain.lock")

    # A non-exclusive run holds a shared gate plus its own per-chain lock.
    File.open(gate_path, File::RDWR | File::CREAT, 0o600) do |gate|
      assert gate.flock(File::LOCK_SH | File::LOCK_NB)
      File.open(c1_lock, File::RDWR | File::CREAT, 0o600) do |chain_holder|
        assert chain_holder.flock(File::LOCK_EX | File::LOCK_NB)
        err = assert_raises(AuditManager::ValidationError) do
          runner.run_chain("other-chain", exclusive: true)
        end
        assert_includes err.message, "another chain run is in progress"
        assert_includes err.message, "run without --exclusive"

        # Non-exclusive runs of distinct chains can share the gate concurrently.
        manifest = nil
        capture_io { manifest = runner.run_chain("other-chain") }
        assert_equal "ok", manifest["status"]
      end
    end

    # An exclusive run holds an exclusive gate, blocking non-exclusive runs.
    File.open(gate_path, File::RDWR) do |gate|
      assert gate.flock(File::LOCK_EX | File::LOCK_NB)
      locked = nil
      capture_io { locked = runner.run_chain("other-chain") }
      assert_equal "skipped_locked", locked["status"]
      assert_equal "locked", locked["stop_reason"]

      err = assert_raises(AuditManager::ValidationError) { runner.run_chain("exclusive-chain", exclusive: true) }
      assert_includes err.message, "another chain run is in progress"
    end

    # A per-chain lock contention still returns the locked manifest, not an error.
    File.open(c1_lock, File::RDWR | File::CREAT, 0o600) do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      locked = runner.run_chain("exclusive-chain", exclusive: true)
      assert_equal "skipped_locked", locked["status"]
      assert_equal "locked", locked["stop_reason"]
    end

    manifest = nil
    capture_io { manifest = runner.run_chain("exclusive-chain", exclusive: true) }
    assert_equal "ok", manifest["status"]
    File.open(gate_path, File::RDWR) do |probe|
      assert probe.flock(File::LOCK_EX | File::LOCK_NB), "global gate must be released after run_chain"
      probe.flock(File::LOCK_UN)
    end
  end

  def test_chain_runner_two_nonexclusive_runs_hold_shared_gate_concurrently
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    script = "#!/usr/bin/env bash\necho ok\n"
    %w[parallel-a parallel-b].each do |id|
      job_store.save(
        { "id" => id, "name" => id, "repo_dir" => @repo_dir, "source_type" => "inline",
          "timeout_sec" => 30, "enabled" => false },
        inline_script: script, creating: true
      )
      chain_store.save({ "id" => "gate-#{id}", "name" => id, "steps" => [id] }, creating: true)
    end

    gate_path = File.join(@config.locks_dir, "chains.lock")
    # Hold a shared gate while both non-exclusive runs start, proving shared
    # claims do not conflict with each other or with an existing reader.
    File.open(gate_path, File::RDWR | File::CREAT, 0o600) do |gate|
      assert gate.flock(File::LOCK_SH | File::LOCK_NB)
      threads = %w[gate-parallel-a gate-parallel-b].map do |chain_id|
        Thread.new { AuditManager::ChainRunner.new(config: @config).run_chain(chain_id) }
      end
      results = threads.map(&:value)
      assert_equal(%w[ok ok], results.map { |manifest| manifest["status"] })
      gate.flock(File::LOCK_UN)
    end
  end

  def test_chain_prefixed_job_lock_does_not_collide_with_chain_lock_namespace
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    script = "#!/usr/bin/env bash\necho ok\n"
    job_store.save(
      { "id" => "chain-demo", "name" => "Chain Prefix Job", "repo_dir" => @repo_dir,
        "source_type" => "inline", "timeout_sec" => 30, "enabled" => false },
      inline_script: script, creating: true
    )
    job_store.save(
      { "id" => "demo-step", "name" => "Demo Step", "repo_dir" => @repo_dir,
        "source_type" => "inline", "timeout_sec" => 30, "enabled" => false },
      inline_script: script, creating: true
    )
    chain_store.save({ "id" => "demo", "name" => "Demo Chain", "steps" => ["demo-step"] }, creating: true)
    job_lock = File.join(@config.job_locks_dir, "chain-demo.lock")
    File.write(job_lock, "")

    File.open(job_lock, File::RDWR) do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      inspector = AuditManager::SystemInspector.new(@config)
      assert_equal [{ "kind" => "job", "id" => "chain-demo", "lock_file" => job_lock }], inspector.active_runs
      refute_predicate(inspector, :any_chain_running?)

      manifest = AuditManager::ChainRunner.new(config: @config).run_chain("demo")
      assert_equal "ok", manifest["status"]
      assert_equal(["ok"], manifest["steps"].map { |step| step["status"] })
    end
  end

  def test_chain_runner_equal_budget_and_timeout_runs_first_step
    job_store = AuditManager::JobStore.new(@config)
    chain_store = AuditManager::ChainStore.new(@config)
    script = "#!/usr/bin/env bash\necho '```json klim-handoff'\necho '{\"continue\": true, \"severity\": \"info\", \"summary\": \"ok\"}'\necho '```'\n"
    job_store.save(
      { "id" => "equal-budget-job", "name" => "Equal Budget", "repo_dir" => @repo_dir,
        "source_type" => "inline", "timeout_sec" => 30, "enabled" => false },
      inline_script: script, creating: true
    )
    chain_store.save(
      { "id" => "equal-budget-chain", "name" => "Equal Budget Chain",
        "steps" => ["equal-budget-job"], "max_duration_sec" => 30 },
      creating: true
    )

    dry_config = AuditManager::Config.new(data_dir: @data_dir, dry_run: true)
    runner = AuditManager::ChainRunner.new(config: dry_config)
    manifest = nil
    capture_io { manifest = runner.run_chain("equal-budget-chain") }
    assert_equal "ok", manifest["status"]
    assert_nil manifest["stop_reason"]
    assert_equal(["ok"], manifest["steps"].map { |s| s["status"] })
  end
end

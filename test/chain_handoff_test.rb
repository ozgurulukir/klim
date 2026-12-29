# frozen_string_literal: true

require_relative "test_helper"

class ChainHandoffTest < AuditManagerTestCase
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

  def test_chain_handoff_extracts_json_containing_inline_triple_backticks
    report = <<~MD
      # Audit Report

      Use ```json klim-handoff``` to mark the envelope.

      ```json klim-handoff
      {"continue": false, "severity": "info", "summary": "Fence with ``` inline", "next_focus": [], "data": {"snippet": "```"}}
      ```
    MD

    result = AuditManager::ChainHandoff.extract(report)
    assert result[:found]
    assert result[:valid], result[:error]
    assert_equal false, result[:data]["continue"]
    assert_equal "Fence with ``` inline", result[:data]["summary"]
    assert_equal "```", result[:data].dig("data", "snippet")
  end

  def test_inline_handoff_json_always_valid_for_oversized_data
    pointer = File.join(@data_dir, "handoff.json")
    handoff = {
      "continue" => true,
      "severity" => "high",
      "summary" => "S" * 900,
      "next_focus" => ["F" * 900, "check auth.rb"],
      "blocker" => "B" * 900,
      "skip" => false,
      "data" => { "blob" => "x" * 12_000, "small" => "ok", "nested" => { "k" => "y" * 9000 } }
    }

    inline = AuditManager::ChainHandoff.build_inline_handoff_json(handoff, 4096, handoff_file: pointer)
    assert_operator inline.bytesize, :<=, 4096
    parsed = JSON.parse(inline)
    assert_equal true, parsed["data_truncated"]
    assert_equal pointer, parsed["full_handoff_file"]
    assert_equal true, parsed["continue"]

    context = AuditManager::ChainHandoff.build_previous_context(
      { "prev_job_id" => "step-1", "step_index" => 2, "total_steps" => 3,
        "chain_id" => "c", "chain_run_id" => "r", "prev_handoff_file" => pointer, "prev_handoff" => handoff }
    )
    fence = context[/```json\n(.*?)\n```/m, 1]
    assert fence, "expected fenced JSON block in previous context"
    assert_operator fence.bytesize, :<=, 4096
    fenced_data = JSON.parse(fence)
    assert_equal true, fenced_data["data_truncated"]
    assert_equal pointer, fenced_data["full_handoff_file"]
    assert_equal "ok", fenced_data["data"]["small"]

    [0, 10, 64, 256, 300].each do |limit|
      tiny = AuditManager::ChainHandoff.build_inline_handoff_json(handoff, limit, handoff_file: pointer)
      assert_operator tiny.bytesize, :<=, [limit, 256].max
      tiny_data = JSON.parse(tiny)
      assert_equal true, tiny_data["data_truncated"]
    end
  end

  def test_normalize_caps_data_blocker_and_honors_env_limit
    deep = { "leaf" => "deep" }
    10.times { deep = { "nested" => deep } }
    data = {
      "long" => "x" * 10_000,
      "deep" => deep,
      "many" => (1..100).to_h { |i| ["k#{i}", i] },
      "small" => 7
    }

    normalized = AuditManager::ChainHandoff.normalize(
      { "blocker" => "B" * 900, "data" => data, "skip" => "true" }
    )
    assert_operator normalized["blocker"].bytesize, :<=, AuditManager::ChainHandoff::MAX_BLOCKER_BYTES
    assert normalized["blocker"].end_with?("...")
    assert_equal false, normalized["skip"]
    assert_equal true, normalized["data_truncated"]
    assert_equal 7, normalized["data"]["small"]
    assert_includes JSON.generate(normalized["data"]["deep"]), "[truncated]"
    refute_includes JSON.generate(normalized["data"]["deep"]), "leaf"
    assert_operator JSON.generate(normalized["data"]).bytesize, :<=, AuditManager::Config::DEFAULT_HANDOFF_DATA_MAX_BYTES

    ENV["KLIM_HANDOFF_DATA_MAX_BYTES"] = "1024"
    tight = AuditManager::ChainHandoff.extract(
      "```json klim-handoff\n#{JSON.generate("data" => data)}\n```",
      max_data_bytes: AuditManager::Config.new.handoff_data_max_bytes
    )
    assert tight[:valid], tight[:error]
    assert_equal true, tight[:data]["data_truncated"]
    assert_operator JSON.generate(tight[:data]["data"]).bytesize, :<=, 1024

    ENV["KLIM_HANDOFF_DATA_MAX_BYTES"] = "invalid"
    assert_equal AuditManager::Config::DEFAULT_HANDOFF_DATA_MAX_BYTES, @config.handoff_data_max_bytes
  end

  def test_extract_validates_expected_keys_and_rejects_invalid_key_lists
    report = "```json klim-handoff\n#{JSON.generate("continue" => true, "summary" => "ok", "data" => { "verified" => true })}\n```"

    missing = AuditManager::ChainHandoff.extract(report, expected_keys: ["continue", "blocker"], expected_data_keys: ["findings"])
    assert missing[:found]
    refute missing[:valid]
    assert_includes missing[:error], "Missing required handoff key(s):"
    assert_includes missing[:error], "blocker"
    assert_includes missing[:error], "data.findings"

    ok = AuditManager::ChainHandoff.extract(report, expected_keys: ["continue", "summary"], expected_data_keys: ["verified"])
    assert ok[:valid], ok[:error]
    assert_equal true, ok[:data]["data"]["verified"]
    assert_equal false, ok[:data]["data_truncated"]

    empty = AuditManager::ChainHandoff.extract(
      "```json klim-handoff\n#{JSON.generate("continue" => false, "summary" => "  ", "data" => { "count" => [] })}\n```",
      expected_keys: ["summary"], expected_data_keys: ["count"]
    )
    refute empty[:valid]
    assert_includes empty[:error], "summary"
    assert_includes empty[:error], "data.count"

    false_values = AuditManager::ChainHandoff.extract(
      "```json klim-handoff\n#{JSON.generate("continue" => false, "summary" => "done", "data" => { "ok" => false })}\n```",
      expected_keys: ["continue"], expected_data_keys: ["ok"]
    )
    assert false_values[:valid], false_values[:error]

    assert_raises(AuditManager::ValidationError) do
      AuditManager::ChainHandoff.extract(report, expected_keys: "continue")
    end
    assert_raises(AuditManager::ValidationError) do
      AuditManager::ChainHandoff.extract(report, expected_data_keys: [""])
    end
    assert_raises(AuditManager::ValidationError) do
      AuditManager::ChainHandoff.extract(report, expected_keys: ["x" * 129])
    end
    assert_raises(AuditManager::ValidationError) do
      AuditManager::ChainHandoff.extract(report, expected_keys: Array.new(33, "k"))
    end
  end

  def test_strict_required_data_keys_are_validated_after_capping
    report = "```json klim-handoff\n#{JSON.generate("continue" => true, "summary" => "ok", "data" => { "findings" => "x" * 12_000 })}\n```"

    result = AuditManager::ChainHandoff.extract(report, max_data_bytes: 1024, expected_data_keys: ["findings"])
    assert result[:found]
    refute result[:valid], "capped-away required data key must fail strict validation"
    assert_includes result[:error], "data.findings"
  end

  def test_inline_handoff_preserves_full_file_pointer_with_long_severity
    handoff = { "continue" => true, "severity" => "E" * 150, "summary" => "ok", "data" => { "big" => "x" * 6000 } }
    pointer = "/tmp/klim-data/chains/chain/runs/run-1/step-01-job/handoff.json"

    inline = AuditManager::ChainHandoff.build_inline_handoff_json(handoff, 256, handoff_file: pointer)
    parsed = JSON.parse(inline)
    assert_operator inline.bytesize, :<=, 256
    assert_equal pointer, parsed["full_handoff_file"]
    assert_equal true, parsed["data_truncated"]
  end

  def test_output_instructions_state_continue_false_contract_and_final_step_noop
    non_final = AuditManager::ChainHandoff.build_output_instructions(step_index: 1, total_steps: 2)
    assert_includes non_final, '"continue": true'
    assert_includes non_final, "continue: false STOPS the chain and skips all remaining steps (skipped_by_handoff)"
    assert_includes non_final, 'Set "skip": true'
    assert_includes non_final, '"blocker": ""'
    assert_includes non_final, '"data": {}'
    assert_includes non_final, "8192"
    assert_includes non_final, "300"
    assert_includes non_final, "raw, unescaped JSON"

    final = AuditManager::ChainHandoff.build_output_instructions(step_index: 2, total_steps: 2)
    assert_includes final, '"continue": true'
    assert_includes final, 'Final step: "continue" is ignored here (continue: false is a no-op).'
  end
end

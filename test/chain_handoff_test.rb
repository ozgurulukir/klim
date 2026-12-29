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

  def test_previous_context_inlines_valid_json_when_handoff_exceeds_inline_limit
    handoff = {
      "continue" => true,
      "severity" => "high",
      "summary" => "Many findings",
      "next_focus" => ["first"],
      "data" => { "findings" => Array.new(60) { |i| { "file" => "lib/file_#{i}.rb", "note" => "x" * 200 } } }
    }
    payload = {
      "prev_job_id" => "job-1", "step_index" => 2, "total_steps" => 2,
      "chain_id" => "chain-1", "chain_run_id" => "run-1", "prev_status" => "completed",
      "prev_report_file" => "/tmp/report.md", "prev_handoff_file" => "/tmp/handoff.json",
      "prev_handoff" => handoff
    }

    context = AuditManager::ChainHandoff.build_previous_context(payload)
    json_block = context[/```json\n(.*)\n```/m, 1]
    parsed = JSON.parse(json_block)

    assert_operator json_block.bytesize, :<=, AuditManager::ChainHandoff::MAX_INLINE_BYTES
    assert_equal true, parsed["truncated"]
    assert_equal "Many findings", parsed["summary"]
    assert_includes context, "- Full Handoff File: /tmp/handoff.json"
  end

  def test_previous_context_inlines_small_handoff_unchanged
    handoff = { "continue" => true, "severity" => "info", "summary" => "ok", "next_focus" => [], "data" => {} }
    payload = {
      "prev_job_id" => "job-1", "step_index" => 2, "total_steps" => 2,
      "chain_id" => "chain-1", "chain_run_id" => "run-1", "prev_status" => "completed",
      "prev_handoff" => handoff
    }

    context = AuditManager::ChainHandoff.build_previous_context(payload)
    parsed = JSON.parse(context[/```json\n(.*)\n```/m, 1])

    assert_equal handoff, parsed
  end
end

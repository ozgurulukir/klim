# frozen_string_literal: true

require_relative "test_helper"

class SchedulerComponentsTest < AuditManagerTestCase
  Scheduler = AuditManager::Scheduler

  def test_cron_parser_accepts_valid_five_field_expressions
    assert_equal({ minute: "*/5", hour: "0-6", day: "1,15", month: "*", weekday: "7" },
                 Scheduler::CronParser.parse_cron("  */5  0-6  1,15  *  7 "))
    assert Scheduler::CronParser.valid_cron_expr?("0 2 * * *")
  end

  def test_cron_parser_rejects_malformed_expressions_with_specific_reasons
    ["* * * *", "60 * * * *", "* * * * L", "5-1 * * * *", "*/0 * * * *", "1,,2 * * * *"].each do |expr|
      error = assert_raises(AuditManager::ValidationError) { Scheduler::CronParser.parse_cron(expr) }
      refute_empty error.message
      refute Scheduler::CronParser.valid_cron_expr?(expr)
    end
  end

  def test_cron_parser_keeps_validation_helpers_private
    assert_respond_to Scheduler::CronParser, :parse_cron
    refute_respond_to Scheduler::CronParser, :validate_cron_fields
    refute_respond_to Scheduler::CronParser, :validate_cron_field_bounds
  end

  def test_unified_diff_renders_hunks_and_normalizes_line_endings
    assert_equal [], Scheduler::UnifiedDiff.unified_diff("a\r\nb\n", "a\nb\n")
    diff = Scheduler::UnifiedDiff.unified_diff("a\nb\nc\n", "a\nB\nc\n")
    assert_includes diff, "@@ -1,3 +1,3 @@"
    assert_includes diff, "-b"
    assert_includes diff, "+B"
    assert_equal ["a", "b"], Scheduler::UnifiedDiff.normalize_diff_lines("a\r\nb\n")
  end

  def test_unified_diff_truncates_long_changes_with_custom_note
    old_text = (1..300).map { |i| "old-#{i}" }.join("\n")
    new_text = (1..300).map { |i| "new-#{i}" }.join("\n")
    diff = Scheduler::UnifiedDiff.unified_diff(old_text, new_text,
                                               truncated_note: "... %{shown}/%{total} ...")
    assert_operator diff.size, :<=, Scheduler::UnifiedDiff::DIFF_MAX_LINES + 1
    assert_match(%r{\.\.\. \d+/\d+ \.\.\.}, diff.last)
  end

  def test_unified_diff_keeps_lcs_helpers_private
    assert_respond_to Scheduler::UnifiedDiff, :unified_diff
    refute_respond_to Scheduler::UnifiedDiff, :lcs_ops
    refute_respond_to Scheduler::UnifiedDiff, :build_unified_hunks
  end

  def test_facade_exposes_extracted_components_and_constants
    assert_equal Scheduler::CronParser::CRON_FIELD_LIMITS, Scheduler::CRON_FIELD_LIMITS
    assert_equal Scheduler::UnifiedDiff::DIFF_MAX_LINES, Scheduler::DIFF_MAX_LINES
    assert_equal Scheduler::CrontabBackend::CRON_BEGIN, Scheduler::CRON_BEGIN
    assert_equal Scheduler::LaunchdBackend::LAUNCHD_PREFIX, Scheduler::LAUNCHD_PREFIX
    assert_equal Scheduler::TaskSchedulerBackend::WINDOWS_FOLDER, Scheduler::WINDOWS_FOLDER
    assert_equal Scheduler.unified_diff("a\n", "b\n"), Scheduler::UnifiedDiff.unified_diff("a\n", "b\n")
    assert_equal Scheduler.parse_cron("1 2 3 4 5"), Scheduler::CronParser.parse_cron("1 2 3 4 5")
    assert_equal Scheduler.valid_cron_expr?("bad"), Scheduler::CronParser.valid_cron_expr?("bad")
  end

  def test_backend_modules_are_included_in_facade
    assert_includes Scheduler.ancestors, Scheduler::CrontabBackend
    assert_includes Scheduler.ancestors, Scheduler::LaunchdBackend
    assert_includes Scheduler.ancestors, Scheduler::TaskSchedulerBackend
  end

  def test_platform_backends_build_expected_artifacts
    job = { "id" => "nightly", "cron_expr" => "30 2 * * 7" }
    scheduler = Scheduler.new(@config, os: :macos)
    plist = scheduler.build_launchd_plist(job)
    assert_includes plist, "<string>io.klim.nightly</string>"
    assert_includes plist, "<key>Weekday</key>\n      <integer>0</integer>"

    win = Scheduler.new(@config, os: :windows)
    args = win.build_schtasks_create_args(job)
    assert_equal "\\Klim\\klim-job-nightly", args[args.index("/TN") + 1]
    assert_includes args, "/SC"
    assert_includes args, "DAILY"
  end

  def test_windows_backend_uses_shared_invalid_id_message
    win = Scheduler.new(@config, os: :windows)
    refute_includes Scheduler.private_instance_methods, :invalid_launchd_id_message
    message = win.send(:invalid_scheduled_id_message, { "id" => "bad\nid" }, :job)
    assert_includes message, "Skipped job with invalid id"
    assert_includes message, "id must start with a letter or digit"
  end
end

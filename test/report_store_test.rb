# frozen_string_literal: true

require_relative "test_helper"

class ReportStoreTest < AuditManagerTestCase
  def test_report_store_handles_same_second_collisions_and_repoints_latest_on_delete
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "collision-job", "name" => "Collision Job", "report_dir" => @config.reports_dir }
    ts = "20261215-120000"

    first = store.write_report(job: job, timestamp_tag: ts, report_body: "# First\n", stderr: "first err\n")
    second = store.write_report(job: job, timestamp_tag: ts, report_body: "# Second\n", stderr: "")

    refute_equal first[:report_path], second[:report_path]
    assert_equal "audit-collision-job-#{ts}.md", File.basename(first[:report_path])
    assert_equal "audit-collision-job-#{ts}-2.md", File.basename(second[:report_path])
    assert File.file?(first[:err_log_path])
    assert_nil second[:err_log_path]
    assert_nil store.err_log_for_report(second[:report_path])
    assert_equal File.realpath(second[:report_path]), store.latest_report_path(job)

    # list_reports recognizes suffixed report filenames and maps job_id cleanly.
    listed = store.list_reports([@config.reports_dir], jobs: [job])
    assert_equal 2, listed.size
    assert_equal(["collision-job", "collision-job"], listed.map { |r| r["job_id"] })

    # Deleting the latest report must re-point latest-<id>.md to the remaining previous report.
    assert store.delete_report!(File.realpath(second[:report_path]))
    assert_equal File.realpath(first[:report_path]), store.latest_report_path(job)

    # Deleting the last remaining report must remove latest-<id>.md (both symlink and copy fallback).
    assert store.delete_report!(File.realpath(first[:report_path]))
    assert_nil store.latest_report_path(job)
    refute_path_exists first[:latest_path]
    refute File.symlink?(first[:latest_path])

    # Simulate copy-fallback (regular file latest-<id>.md, e.g. Windows without symlink privilege).
    third = store.write_report(job: job, timestamp_tag: "20261215-120005", report_body: "# Third\n")
    FileUtils.rm_f(third[:latest_path])
    File.write(third[:latest_path], "# Third\n")
    assert store.delete_report!(File.realpath(third[:report_path]))
    refute_path_exists third[:latest_path], "Copy-fallback latest file must be removed when last report is deleted"
  end

  def test_delete_report_unlinks_in_root_err_log_symlink_without_deleting_target
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "symlink-err", "name" => "Symlink Err", "report_dir" => @config.reports_dir }
    written = store.write_report(job: job, timestamp_tag: "20261215-140000", report_body: "# Report\n", stderr: "err\n")

    victim = File.join(@config.reports_dir, "unrelated-victim.md")
    File.write(victim, "# keep me\n")
    err_link = written[:report_path].sub(/\.md\z/, ".err.log")
    FileUtils.rm_f(err_link)
    File.symlink(victim, err_link)

    assert store.delete_report!(File.realpath(written[:report_path]))

    refute_path_exists written[:report_path]
    refute File.symlink?(err_link), "the symlink itself must be unlinked"
    assert File.file?(victim), "the in-root symlink target must survive deletion"
    assert_equal "# keep me\n", File.read(victim)
  end

  def test_delete_report_rejects_err_log_symlink_escaping_report_dir
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "escape-err", "name" => "Escape Err", "report_dir" => @config.reports_dir }
    written = store.write_report(job: job, timestamp_tag: "20261215-140001", report_body: "# Report\n", stderr: "err\n")

    outside = File.join(@tmp_dir, "outside-victim.md")
    File.write(outside, "# keep\n")
    err_link = written[:report_path].sub(/\.md\z/, ".err.log")
    FileUtils.rm_f(err_link)
    File.symlink(outside, err_link)

    assert store.delete_report!(File.realpath(written[:report_path]))
    assert File.symlink?(err_link), "an escaping symlink must not be unlinked"
    assert_equal "# keep\n", File.read(outside)
  end

  def test_delete_report_unlinks_dangling_err_log_symlink
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "dangling-err", "name" => "Dangling Err", "report_dir" => @config.reports_dir }
    written = store.write_report(job: job, timestamp_tag: "20261215-140002", report_body: "# Report\n", stderr: "err\n")

    missing_target = File.join(@config.reports_dir, "does-not-exist.err.log")
    err_link = written[:report_path].sub(/\.md\z/, ".err.log")
    FileUtils.rm_f(err_link)
    File.symlink(missing_target, err_link)

    assert store.delete_report!(File.realpath(written[:report_path]))
    refute_path_exists written[:report_path]
    refute File.symlink?(err_link), "a dangling .err.log symlink must be unlinked"
  end

  def test_report_store_blocks_symlink_escape_handles_glob_chars_and_validates_report_dir
    store = AuditManager::ReportStore.new(@config)

    # Custom report_dir with glob metacharacters like [2026].
    glob_dir = File.join(@tmp_dir, "reports[2026]")
    FileUtils.mkdir_p(glob_dir)
    outside_secret = File.join(@tmp_dir, "secret.md")
    File.write(outside_secret, "# Top Secret\n")

    job = { "id" => "glob-job", "name" => "Glob Job", "report_dir" => glob_dir }
    written = store.write_report(job: job, timestamp_tag: "20261215-130000", report_body: "# Safe\n")

    # Symlink inside report_dir pointing outside must be ignored by list_reports and latest_report_path.
    escape_link = File.join(glob_dir, "audit-escape-20261215-130001.md")
    File.symlink(outside_secret, escape_link)
    listed = store.list_reports([glob_dir], jobs: [job])
    assert_equal([File.realpath(written[:report_path])], listed.map { |r| r["path"] })

    escape_latest = File.join(glob_dir, "latest-escape.md")
    File.symlink(outside_secret, escape_latest)
    assert_nil store.latest_report_path({ "id" => "escape", "report_dir" => glob_dir })

    # Empty or nil report_dir falls back to @config.reports_dir instead of CWD.
    assert_equal File.expand_path(@config.reports_dir), store.resolve_report_dir({ "id" => "x", "report_dir" => "" })
    assert_equal File.expand_path(@config.reports_dir), store.resolve_report_dir({ "id" => "x", "report_dir" => nil })

    # JobStore rejects filesystem root and existing regular files as report_dir.
    job_store = AuditManager::JobStore.new(@config)
    err_root = assert_raises(AuditManager::ValidationError) do
      job_store.save({
                       "id" => "bad-root-report-dir",
                       "name" => "Bad Root",
                       "repo_dir" => @repo_dir,
                       "audit_prompt" => "Check repo",
                       "timeout_sec" => 60,
                       "report_dir" => File::SEPARATOR
                     })
    end
    assert_includes err_root.message, "filesystem root"

    err_file = assert_raises(AuditManager::ValidationError) do
      job_store.save({
                       "id" => "bad-file-report-dir",
                       "name" => "Bad File",
                       "repo_dir" => @repo_dir,
                       "audit_prompt" => "Check repo",
                       "timeout_sec" => 60,
                       "report_dir" => outside_secret
                     })
    end
    assert_includes err_file.message, "is a file, not a directory"
  end

  def test_report_store_resolve_safe_path_rejects_symlink_escape_and_bad_extension
    store = AuditManager::ReportStore.new(@config)
    roots = store.allowed_roots([])

    outside = File.join(@tmp_dir, "outside-secret.md")
    File.write(outside, "secret\n")
    link = File.join(@config.reports_dir, "escape-link.md")
    File.symlink(outside, link)
    assert_nil store.resolve_safe_path(link, allowed_roots: roots)
    assert_nil store.resolve_safe_path("escape-link.md", allowed_roots: roots)

    txt = File.join(@config.reports_dir, "notes.txt")
    File.write(txt, "not a report\n")
    assert_nil store.resolve_safe_path(txt, allowed_roots: roots)

    get "/reports?file=#{URI.encode_www_form_component(link)}"
    assert_equal 403, last_response.status

    get "/reports?file=#{URI.encode_www_form_component(txt)}"
    assert_equal 403, last_response.status

    [nil, { "foo" => "bar" }, ["escape-link.md"], 42].each do |bad|
      assert_nil store.resolve_safe_path(bad, allowed_roots: roots), "expected nil for #{bad.inspect}"
    end
  end

  def test_report_latest_copy_fallback_resolves_to_newest_report
    job = { "id" => "copy-job", "report_dir" => @config.reports_dir }
    store = AuditManager::ReportStore.new(@config)
    result = store.write_report(job: job, timestamp_tag: "20260101-000000", report_body: "# Report\n")
    report_path = result[:report_path]
    latest_path = result[:latest_path]

    # Simulate the Windows copy fallback: latest-<id>.md is a regular copy.
    FileUtils.rm_f(latest_path)
    File.write(latest_path, File.read(report_path))

    assert_equal File.realpath(report_path), store.latest_report_path(job)
    items = store.list_reports([@config.reports_dir], jobs: [job])
    latest_item = items.find { |i| i["filename"] == File.basename(report_path) }
    assert_equal true, latest_item["is_latest"]
  end

  def test_opt_in_context_report_is_inlined_into_prompt_with_truncation
    dump = File.join(@tmp_dir, "prompt-dump.txt")
    runner = AuditManager::Runner.new(config: @config)
    capture = lambda do |_env, cmd, *_rest|
      File.write(dump, cmd.last.to_s)
      ["", "", 0, "ok"]
    end

    report_store = AuditManager::ReportStore.new(@config)
    written = report_store.write_report(job: { "id" => "ctx-source", "report_dir" => @config.reports_dir },
                                        timestamp_tag: "20260101-000000", report_body: "# Prior Findings\nSECRET_CONTEXT_MARKER\n")
    report_path = written[:report_path]

    store = AuditManager::JobStore.new(@config)
    attrs = { "id" => "ctx-job", "name" => "Context Job", "enabled" => true,
              "repo_dir" => @repo_dir, "agent_type" => "custom", "agent_bin" => "ruby",
              "source_type" => "prompt", "audit_prompt" => "BASE_PROMPT", "timeout_sec" => 60,
              "context_report_path" => report_path }
    store.save(attrs, creating: true)

    runner.stub(:execute_with_timeout, capture) do
      rec = runner.run_job("ctx-job")
      assert_equal "ok", rec["status"], rec.inspect
    end
    prompt = File.read(dump)
    assert_includes prompt, "BASE_PROMPT"
    assert_includes prompt, "SECRET_CONTEXT_MARKER"
    assert_includes prompt, "Referenced Report Context"

    saved_cap = ENV["KLIM_INLINE_REPORT_MAX_BYTES"]
    ENV["KLIM_INLINE_REPORT_MAX_BYTES"] = "20"
    begin
      runner.stub(:execute_with_timeout, capture) { runner.run_job("ctx-job") }
      prompt = File.read(dump)
      assert_includes prompt, "truncated at 20 bytes"
      refute_includes prompt, "SECRET_CONTEXT_MARKER"
    ensure
      saved_cap.nil? ? ENV.delete("KLIM_INLINE_REPORT_MAX_BYTES") : ENV["KLIM_INLINE_REPORT_MAX_BYTES"] = saved_cap
    end
  end

  def test_context_report_path_rejects_non_markdown_and_escaping_symlinks
    store = AuditManager::JobStore.new(@config)
    base = { "id" => "ctx-invalid", "name" => "Invalid Context", "repo_dir" => @repo_dir,
             "source_type" => "prompt", "audit_prompt" => "x", "timeout_sec" => 60 }

    err = assert_raises(AuditManager::ValidationError) do
      store.save(base.merge("context_report_path" => "notes.txt"), creating: true)
    end
    assert_includes err.message, ".md"

    outside = File.join(@tmp_dir, "outside.md")
    File.write(outside, "secret\n")
    link = File.join(@config.reports_dir, "escape.md")
    File.symlink(outside, link)
    store.save(base.merge("context_report_path" => link), creating: true)
    rec = AuditManager::AgentRegistry.stub(:resolve_binary, "/fake/agy") do
      AuditManager::Runner.new(config: @config).run_job("ctx-invalid")
    end
    assert_equal "error", rec["status"]
    assert_includes File.read(rec["report_file"]), "not an allowed Markdown report"
  end

  def test_report_store_allocates_report_paths_atomically_under_concurrent_writes
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "race-job", "report_dir" => @config.reports_dir }
    tag = "20261215-120000"

    original_write_text = AuditManager::AtomicFile.method(:write_text)
    first_writer_at_write = Queue.new
    release_first_writer = Queue.new
    calls = 0
    calls_lock = Mutex.new

    # Pause the first content write until a second writer has also passed the
    # path-allocation step. Without an atomic reservation both writers pick
    # the same path and the second rename silently overwrites the first.
    blocking_write = lambda do |path, content, **kwargs|
      is_first = calls_lock.synchronize do
        calls += 1
        calls == 1
      end
      if is_first
        first_writer_at_write << true
        release_first_writer.pop
      end
      original_write_text.call(path, content, **kwargs)
    end

    results = [nil, nil]
    errors = [nil, nil]

    AuditManager::AtomicFile.stub(:write_text, blocking_write) do
      writer_one = Thread.new do
        results[0] = store.write_report(job: job, timestamp_tag: tag, report_body: "# Writer One\n")
      rescue StandardError => e
        errors[0] = e
      end

      Timeout.timeout(5) { first_writer_at_write.pop }

      writer_two = Thread.new do
        results[1] = store.write_report(job: job, timestamp_tag: tag, report_body: "# Writer Two\n")
      rescue StandardError => e
        errors[1] = e
      end

      release_first_writer << true
      [writer_one, writer_two].each(&:join)
    end

    assert_nil errors[0], errors[0]&.full_message.to_s
    assert_nil errors[1], errors[1]&.full_message.to_s
    refute_nil results[0]
    refute_nil results[1]
    refute_equal results[0][:report_path], results[1][:report_path],
                 "simultaneous writes must not receive the same report path"
    assert_includes File.read(results[0][:report_path]), "Writer One"
    assert_includes File.read(results[1][:report_path]), "Writer Two"
  end

  def test_report_store_rejects_traversal_in_job_id_and_timestamp_tag
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "traversal-job", "report_dir" => @config.reports_dir }

    escaped_tag = File.expand_path(File.join(@config.reports_dir, "audit-traversal-job-../../../PWNED.md"))
    bad_utf8 = "\xFFbad".dup.force_encoding("UTF-8")
    ["../../../PWNED", "../../PWNED", "/abs/PWNED", "sub/PWNED", "..", bad_utf8].each do |bad_tag|
      err = assert_raises(AuditManager::ValidationError, "expected rejection of tag #{bad_tag.inspect}") do
        store.write_report(job: job, timestamp_tag: bad_tag, report_body: "# Bad\n")
      end
      assert_includes err.message, "timestamp"
    end
    refute_path_exists escaped_tag, "traversal tag must not create files outside report_dir"

    escaped_id = File.expand_path(File.join(@config.reports_dir, "audit-../../../evil-20261215-120000.md"))
    ["../../../evil", "../../evil", "/abs/evil", "a/b", "..", bad_utf8].each do |bad_id|
      err = assert_raises(AuditManager::ValidationError, "expected rejection of id #{bad_id.inspect}") do
        store.write_report(job: job.merge("id" => bad_id), timestamp_tag: "20261215-120000", report_body: "# Bad\n")
      end
      assert_includes err.message, "job id"
    end
    refute_path_exists escaped_id, "traversal id must not create files outside report_dir"
    assert_empty Dir.glob(File.join(@config.reports_dir, "*")), "no reports should be written for rejected inputs"
  end

  def test_delete_report_reconciles_latest_pointer_when_err_log_deletion_fails
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "err-fail", "name" => "Err Fail", "report_dir" => @config.reports_dir }
    first = store.write_report(job: job, timestamp_tag: "20261215-150000", report_body: "# First\n", stderr: "first err\n")
    second = store.write_report(job: job, timestamp_tag: "20261215-150001", report_body: "# Second\n", stderr: "second err\n")
    err_path = second[:report_path].sub(/\.md\z/, ".err.log")
    original_delete = File.method(:delete)

    failing_delete = lambda do |path|
      raise Errno::EACCES, "locked" if path.to_s == err_path

      original_delete.call(path)
    end
    result = File.stub(:delete, failing_delete) { store.delete_report!(File.realpath(second[:report_path])) }

    assert result, "deleting the report must succeed even when err-log cleanup fails"
    refute_path_exists second[:report_path]
    assert_path_exists err_path, "the locked err log remains behind"
    assert_equal File.realpath(first[:report_path]), store.latest_report_path(job), "latest pointer must not dangle"

    # A concurrent ENOENT on the err log must also leave the pointer consistent.
    third = store.write_report(job: job, timestamp_tag: "20261215-150002", report_body: "# Third\n", stderr: "third err\n")
    third_err = third[:report_path].sub(/\.md\z/, ".err.log")
    enoent_delete = lambda do |path|
      raise Errno::ENOENT, "already gone" if path.to_s == third_err

      original_delete.call(path)
    end
    assert File.stub(:delete, enoent_delete) { store.delete_report!(File.realpath(third[:report_path])) }
    assert_equal File.realpath(first[:report_path]), store.latest_report_path(job)
  end

  def test_report_listing_and_scans_skip_non_utf8_job_ids_and_filenames
    store = AuditManager::ReportStore.new(@config)
    valid_job = { "id" => "valid-job", "name" => "Valid", "report_dir" => @config.reports_dir }
    written = store.write_report(job: valid_job, timestamp_tag: "20261215-160000", report_body: "# Valid\n")
    bad_id = "bad\xFFid".dup.force_encoding(Encoding::UTF_8)

    # Invalid UTF-8 in jobs.json is rejected at the store boundary now (see
    # StoresTest#test_invalid_utf8_store_files_raise_actionable_validation_error),
    # so feed ReportStore a non-UTF-8 job id directly: its own guard must still
    # skip such ids instead of crashing report listing and newest-report scans.
    bad_job = { "id" => bad_id, "name" => "Bad" }
    jobs = [valid_job, bad_job]

    assert_nil store.latest_report_path(bad_job)
    assert_equal File.realpath(written[:report_path]), store.latest_report_path(valid_job)
    assert_equal([File.realpath(written[:report_path])],
                 store.list_reports([@config.reports_dir], jobs: jobs).map { |r| r["path"] })

    # Non-UTF-8 .md filenames must be skipped by listing and newest-report scans.
    bad_md = File.join(@config.reports_dir, "audit-bad\xFFid-20261215-160001.md".b)
    File.binwrite(bad_md, "# Bad\n".b)
    assert_equal([File.realpath(written[:report_path])],
                 store.list_reports([@config.reports_dir], jobs: jobs).map { |r| r["path"] })
    assert_equal File.realpath(written[:report_path]), store.send(:find_newest_job_report, @config.reports_dir, "valid-job")
    assert_nil store.send(:infer_job_id_from_filename, "audit-bad\xFFid-20261215-160001.md".dup.force_encoding(Encoding::UTF_8))

    get "/reports"
    assert_predicate last_response, :ok?
  end

  def test_report_listing_exposes_err_log_size_for_non_empty_stderr_only
    store = AuditManager::ReportStore.new(@config)
    job = { "id" => "stderr-size-job", "name" => "Stderr Size Job", "report_dir" => @config.reports_dir }
    clean = store.write_report(job: job, timestamp_tag: "20261215-170000", report_body: "# Clean\n")
    noisy = store.write_report(job: job, timestamp_tag: "20261215-170001", report_body: "# Noisy\n", stderr: "warning line\n")

    by_path = store.list_reports([@config.reports_dir], jobs: [job]).to_h { |item| [item["path"], item] }
    assert_equal 0, by_path.fetch(File.realpath(clean[:report_path]))["err_log_size"]
    assert_equal "warning line\n".bytesize, by_path.fetch(File.realpath(noisy[:report_path]))["err_log_size"]
    assert_equal File.realpath(noisy[:err_log_path]), by_path.fetch(File.realpath(noisy[:report_path]))["err_log"]
  end
end

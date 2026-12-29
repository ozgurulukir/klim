# frozen_string_literal: true

require_relative "test_helper"

class HistoryAndLogsTest < AuditManagerTestCase
  def test_history_tail_count_and_summary_tolerate_bad_lines
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "a", "status" => "ok", "timestamp" => "t1" })
    history.append({ "job_id" => "b", "status" => "error", "timestamp" => "t2" })
    File.open(@config.history_file, "a") { |f| f.write("123\n\"str\"\nnot json\n") }

    assert_equal(%w[b a], history.all(limit: 2).map { |r| r["job_id"] })
    assert_equal 2, history.all.size
    summary = history.summary
    assert_equal 2, summary["total"]
    assert_equal 1, summary["ok"]
    assert_equal 2, history.count
  end

  def test_history_all_with_non_positive_limit_returns_empty
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "a", "status" => "ok" })

    assert_empty history.all(limit: 0)
    assert_empty history.all(limit: -5)
  end

  def test_history_trim_keeps_only_newest_records_after_append
    history = AuditManager::HistoryStore.new(@config)
    # Padding sized so KEEP_RECORDS records still fit within MAX_BYTES.
    padding = "x" * 900
    total = AuditManager::HistoryStore::KEEP_RECORDS + 1_000

    File.open(@config.history_file, "w") do |f|
      total.times do |i|
        f.puts(JSON.generate({ "job_id" => "job-#{i}", "status" => "ok", "pad" => padding }))
      end
    end
    assert_operator File.size(@config.history_file), :>, AuditManager::HistoryStore::MAX_BYTES

    history.append({ "job_id" => "newest", "status" => "ok", "pad" => padding })

    records = history.all
    assert_equal AuditManager::HistoryStore::KEEP_RECORDS, records.size
    assert_equal "newest", records.first["job_id"]
  end

  def test_history_trim_reports_write_failure_and_preserves_original_history
    history = AuditManager::HistoryStore.new(@config)
    padding = "x" * 1024
    total = AuditManager::HistoryStore::KEEP_RECORDS + 1_000

    File.open(@config.history_file, "w") do |f|
      total.times do |i|
        f.puts(JSON.generate({ "job_id" => "old-#{i}", "status" => "ok", "pad" => padding }))
      end
    end
    original_size = File.size(@config.history_file)
    assert_operator original_size, :>, AuditManager::HistoryStore::MAX_BYTES

    # Inject a failure when retention renames its temp file into place. The
    # original history must remain intact and append must surface the error
    # instead of silently reporting success.
    original_rename = File.method(:rename)
    failing_rename = lambda do |src, dst|
      raise Errno::ENOSPC, "no space" if src.to_s.include?(".tmp.")

      original_rename.call(src, dst)
    end

    File.stub(:rename, failing_rename) do
      err = assert_raises(AuditManager::RetentionError) do
        history.append({ "job_id" => "newest", "status" => "ok", "pad" => padding })
      end
      assert_includes err.message, "no space"
      assert_kind_of Errno::ENOSPC, err.cause
    end

    assert_operator File.size(@config.history_file), :>=, original_size
    assert_equal total + 1, history.count
    assert_equal "newest", history.all.first["job_id"]
    assert_empty Dir.glob("#{@config.history_file}.tmp.*"), "temp file must be cleaned up on failure"
  end

  def test_history_trim_enforces_byte_budget_with_oversized_record
    history = AuditManager::HistoryStore.new(@config)
    huge = "y" * (AuditManager::HistoryStore::MAX_BYTES + 1024)

    File.open(@config.history_file, "w") do |f|
      f.puts(JSON.generate({ "job_id" => "old", "pad" => "z" * 1024 }))
      f.puts(JSON.generate({ "job_id" => "huge", "pad" => huge }))
    end
    assert_operator File.size(@config.history_file), :>, AuditManager::HistoryStore::MAX_BYTES

    history.append({ "job_id" => "newest", "status" => "ok" })

    assert_operator File.size(@config.history_file), :<=, AuditManager::HistoryStore::MAX_BYTES
    ids = history.all.map { |record| record["job_id"] }
    refute_includes ids, "huge"
    assert_includes ids, "newest"
  end

  def test_system_inspector_read_log_uses_bounded_tail
    @config.ensure_directories!
    path = File.join(@config.logs_dir, "cron.log")
    File.open(path, "wb") do |f|
      5_000.times { |i| f.puts("line-#{i} " + ("x" * 40)) }
    end

    inspector = AuditManager::SystemInspector.new(@config)
    result = File.stub(:binread, ->(*) { raise "full-file read detected" }) do
      inspector.read_log("cron", tail_lines: 5)
    end
    assert_equal 5, result[:lines].size
    assert_equal "line-4999 " + ("x" * 40), result[:lines].last
    assert_equal 5_000, result[:total_lines]
    assert_equal File.size(path), result[:size_bytes]
  end

  def test_log_writer_rotates_oversized_log
    @config.ensure_directories!
    path = File.join(@config.logs_dir, "ui-spawn.log")
    File.write(path, "a" * 128)
    AuditManager::LogWriter.rotate_if_needed!(path, max_bytes: 64)
    assert_equal 0, File.size(path)
    assert_equal 128, File.size("#{path}.1")
  end

  def test_log_writer_serializes_concurrent_rotations_without_losing_backups
    @config.ensure_directories!
    path = File.join(@config.logs_dir, "ui-spawn-concurrent.log")
    File.write(path, "a" * 128)
    # A pre-existing backup must be archived, not overwritten, when the log
    # rotates; this proves the archive path is exercised under contention.
    File.write("#{path}.1", "old-backup")

    # Two callers start together. The lock must serialize them; the second
    # caller re-checks the size under the lock and sees the fresh empty log.
    started = Queue.new
    go = Queue.new
    results = [nil, nil]
    errors = [nil, nil]
    threads = 2.times.map do |i|
      Thread.new do
        started << :ready
        go.pop
        results[i] = AuditManager::LogWriter.rotate_if_needed!(path, max_bytes: 64)
      rescue StandardError => e
        errors[i] = e
      end
    end
    2.times { started.pop }
    2.times { go << :now }
    Timeout.timeout(10) { threads.each(&:join) }

    assert_nil errors[0], errors[0]&.full_message.to_s
    assert_nil errors[1], errors[1]&.full_message.to_s
    assert_equal 1, results.count(true), "only one caller should rotate the oversized log"
    assert_equal 1, results.count(false), "the second caller should see the fresh log and skip rotation"
    assert_equal 0, File.size(path)
    assert_equal 128, File.size("#{path}.1")
    archives = Dir.glob("#{path}.1.*")
    assert archives.any? { |archive| File.read(archive) == "old-backup" },
           "the pre-existing backup should be preserved in an archive"
  end

  def test_log_writer_lock_path_is_derived_from_the_log_path
    log_path = File.join(@tmp_dir, "logs", "x.log")
    lock_path = AuditManager::LogWriter.send(:lock_path_for, log_path)
    assert lock_path.start_with?("#{@tmp_dir}#{File::SEPARATOR}locks#{File::SEPARATOR}"),
           "expected #{lock_path} under #{File.join(@tmp_dir, "locks")}"
  end

  def test_system_inspector_job_running_distinguishes_contended_from_unavailable_lock
    skip "chmod-based permission checks do not apply to root" if Process.uid.zero?

    @config.ensure_directories!
    job_id = "lock-probe"
    lock_path = File.join(@config.job_locks_dir, "#{job_id}.lock")
    File.write(lock_path, "")
    inspector = AuditManager::SystemInspector.new(@config)

    File.open(lock_path, File::RDWR) do |holder|
      holder.flock(File::LOCK_EX)
      assert_equal true, inspector.job_running?(job_id)
    end
    assert_equal false, inspector.job_running?(job_id)

    begin
      File.chmod(0o400, lock_path)
      unless AuditManager::Platform.windows?
        assert_equal false, inspector.job_running?(job_id)
        File.chmod(0o000, lock_path)
      end
      assert_equal :unknown, inspector.job_running?(job_id)
    ensure
      File.chmod(0o600, lock_path)
    end
  end

  def test_system_inspector_job_running_handles_symlink_and_vanishing_locks
    @config.ensure_directories!
    inspector = AuditManager::SystemInspector.new(@config)

    dangling_id = "dangling-lock"
    dangling_path = File.join(@config.job_locks_dir, "#{dangling_id}.lock")
    File.symlink(File.join(@tmp_dir, "missing-target.lock"), dangling_path)
    begin
      assert_equal :unknown, inspector.job_running?(dangling_id)
    ensure
      FileUtils.rm_f(dangling_path)
    end

    target = File.join(@tmp_dir, "real-target.lock")
    File.write(target, "")
    live_id = "live-symlink-lock"
    live_path = File.join(@config.job_locks_dir, "#{live_id}.lock")
    File.symlink(target, live_path)
    begin
      assert_equal :unknown, inspector.job_running?(live_id)
    ensure
      FileUtils.rm_f(live_path)
    end

    vanished_id = "vanished-lock"
    vanished_path = File.join(@config.job_locks_dir, "#{vanished_id}.lock")
    File.write(vanished_path, "")
    File.stub(:open, ->(*_args, **_kwargs) { raise Errno::ENOENT, vanished_path }) do
      assert_equal false, inspector.job_running?(vanished_id)
    end
  end

  def test_history_readers_hold_shared_lock_while_writer_rewrites
    [[:all, lambda(&:all)], [:tail, ->(h) { h.tail(5) }], [:count, lambda(&:count)]].each do |label, reader_fn|
      FileUtils.rm_f(@config.history_file)
      history = AuditManager::HistoryStore.new(@config)
      history.append({ "job_id" => "kept-#{label}", "status" => "ok", "timestamp" => "t1" })
      good_content = File.binread(@config.history_file)

      # Hold the exclusive lock on the stable lock file and leave a partial
      # JSON line on disk. A reader must wait on that same lock instead of
      # parsing (and silently dropping) the partial line.
      lock_file = File.join(@config.locks_dir, "_history_store.lock")
      File.open(@config.history_file, File::RDWR) do |writer|
        File.open(lock_file, File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          writer.truncate(0)
          writer.write('{"job_id":"partial",')
          writer.flush

          reader_started = Queue.new
          result = Queue.new
          reader = Thread.new do
            reader_started << true
            result << reader_fn.call(history)
          end
          reader_started.pop

          completed_early = false
          begin
            Timeout.timeout(0.2) do
              sleep 0.01 while result.empty?
              completed_early = true
            end
          rescue Timeout::Error
            # Expected: a locked reader waits for the writer to release LOCK_EX.
          end
          refute completed_early, "#{label} must wait for the writer's LOCK_EX instead of reading a partial line"

          writer.truncate(0)
          writer.write(good_content)
          writer.flush
          lock.flock(File::LOCK_UN)

          records = result.pop
          if label == :count
            assert_equal 1, records, "#{label} must return the complete count"
          else
            assert_equal 1, records.size, "#{label} must return the complete record"
            assert_equal "kept-#{label}", records.first["job_id"]
          end
          reader.join
        end
      end
    end
  end

  def test_log_writer_bounds_archive_count_across_repeated_rotations
    @config.ensure_directories!
    path = File.join(@config.logs_dir, "bounded-rotations.log")
    limit = AuditManager::LogWriter::MAX_ARCHIVES
    (limit + 4).times do
      File.write(path, "a" * 128)
      AuditManager::LogWriter.rotate_if_needed!(path, max_bytes: 64)
    end

    archives = Dir.glob("#{path}.1.*")
    assert_equal limit, archives.size, "archives must be pruned to the configured cap"
    assert_equal 0, File.size(path)
    assert_equal 128, File.size("#{path}.1")
  end

  def test_scheduled_run_rotates_oversized_cron_log
    create_sample_job("sched-log-rotate")
    cron_log = File.join(@config.logs_dir, "cron.log")
    oversized = AuditManager::LogWriter::MAX_BYTES + 1
    File.write(cron_log, "x" * oversized)

    # The scheduled command generated for cron/launchd/schtasks invokes this
    # same CLI `run` path; dry-run avoids spawning an external agent.
    argv = AuditManager::Scheduler.new(@config).send(:job_command_argv, "sched-log-rotate")
    assert_equal "run", argv[-2]
    assert_equal "sched-log-rotate", argv[-1]

    ENV["AUDIT_DRY_RUN"] = "1"
    begin
      code, _out, err = run_cli(argv.drop(2))
      assert_equal 0, code, err
    ensure
      ENV.delete("AUDIT_DRY_RUN")
    end

    assert_equal 0, File.size(cron_log), "a scheduled run must rotate cron.log"
    assert_equal oversized, File.size("#{cron_log}.1")
  end

  def test_status_probes_use_shared_locks_without_disturbing_exclusive_runs
    @config.ensure_directories!
    inspector = AuditManager::SystemInspector.new(@config)
    gc = AuditManager::WorktreeGC.new(@config)
    job_id = "shared-probe-job"
    job_lock = File.join(@config.job_locks_dir, "#{job_id}.lock")
    chain_lock = File.join(@config.chain_locks_dir, "shared-probe.lock")

    File.open(job_lock, File::RDWR | File::CREAT, 0o600) do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      assert_equal true, inspector.job_running?(job_id)
      assert_equal true, inspector.job_running?(job_id)
    end
    assert_equal false, inspector.job_running?(job_id)

    File.open(job_lock, File::RDWR) do |shared|
      assert shared.flock(File::LOCK_SH | File::LOCK_NB)
      assert_equal false, inspector.job_running?(job_id)
      shared.flock(File::LOCK_UN)
    end

    File.open(chain_lock, File::RDWR | File::CREAT, 0o600) do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      assert_equal true, gc.send(:chain_running?)
    end
    assert_equal false, gc.send(:chain_running?)

    # A transient shared probe must not cause a real exclusive claim to fail.
    File.open(job_lock, File::RDWR) do |file|
      acquired = Queue.new
      releaser = Thread.new do
        File.open(job_lock, File::RDWR) do |shared|
          shared.flock(File::LOCK_SH | File::LOCK_NB)
          acquired << true
          sleep(0.003)
          shared.flock(File::LOCK_UN)
        end
      end
      acquired.pop
      assert_equal true, AuditManager::AtomicFile.try_exclusive_lock(file)
      releaser.join
      file.flock(File::LOCK_UN)
    end
  end

  def test_history_readers_skip_invalid_utf8_lines
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "a", "status" => "ok", "timestamp" => "t1" })
    history.append({ "job_id" => "b", "status" => "error", "timestamp" => "t2" })
    File.binwrite(@config.history_file,
                  File.binread(@config.history_file) +
                  "{\"job_id\":\"bad\xFFid\",\"status\":\"ok\"}\n".b +
                  "\xFFnot json\n".b)

    assert_equal(%w[b a], history.all.map { |r| r["job_id"] })
    assert_equal(%w[b a], history.all(limit: 5).map { |r| r["job_id"] })
    assert_equal(%w[b a], history.tail(5).map { |r| r["job_id"] })
    assert_equal 2, history.count
    assert_equal 2, history.summary["total"]

    get "/"
    assert_predicate last_response, :ok?
    get "/api/status"
    assert_predicate last_response, :ok?
    assert_equal 2, JSON.parse(last_response.body)["total_runs"]
    get "/reports"
    assert_predicate last_response, :ok?
  end

  def test_history_trim_retains_newest_record_when_it_exceeds_max_bytes
    history = AuditManager::HistoryStore.new(@config)
    %w[one two three].each { |id| history.append({ "job_id" => id, "status" => "ok" }) }
    history.append({ "job_id" => "huge", "status" => "ok", "pad" => "y" * (AuditManager::HistoryStore::MAX_BYTES + 100) })

    assert_operator File.size(@config.history_file), :<=, AuditManager::HistoryStore::MAX_BYTES
    records = history.all
    assert_operator records.size, :>=, 1
    assert_equal "huge", records.first["job_id"], "an oversized newest record must be capped, not dropped"
    assert_equal records.size, history.count
    assert_equal records.size, history.summary["total"]
  end

  def test_history_trim_terminates_on_oversized_non_string_record_with_one_byte_string
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "keep", "status" => "ok" })
    oversized = { "k" => "x", "nums" => Array.new((AuditManager::HistoryStore::MAX_BYTES / 2) + 100, 1) }

    history.append(oversized)

    assert_operator File.size(@config.history_file), :<=, AuditManager::HistoryStore::MAX_BYTES
    assert_equal(["keep"], history.all.map { |record| record["job_id"] })
  end

  def test_system_inspector_read_tail_lines_caps_scanned_bytes
    @config.ensure_directories!
    path = File.join(@config.logs_dir, "cron.log")
    File.open(path, "wb") do |f|
      300.times { |i| f.puts("line-#{i} " + ("z" * 100)) }
    end

    inspector = AuditManager::SystemInspector.new(@config)
    lines = inspector.read_tail_lines(path, 500, max_scan_bytes: 2_048)
    assert_operator lines.size, :>, 0
    assert_operator lines.size, :<, 50
    assert_equal "line-299 " + ("z" * 100), lines.last
  end

  def test_system_inspector_read_log_and_clear_log_reject_symlinks
    skip "symlinks are not available" if AuditManager::Platform.windows?

    @config.ensure_directories!
    external = File.join(@tmp_dir, "outside-secret.log")
    File.write(external, "do-not-read-or-truncate\n")
    cron_link = File.join(@config.logs_dir, "cron.log")
    File.symlink(external, cron_link)

    dangling_target = File.join(@tmp_dir, "must-not-exist.log")
    ui_link = File.join(@config.logs_dir, "ui-spawn.log")
    File.symlink(dangling_target, ui_link)

    inspector = AuditManager::SystemInspector.new(@config)
    res = inspector.read_log("cron")
    assert_equal false, res[:exists]
    assert_empty res[:lines]
    assert_equal "", res[:content]

    assert_equal false, inspector.clear_log!("cron")
    assert_equal "do-not-read-or-truncate\n", File.read(external)

    assert_equal false, inspector.clear_log!("ui-spawn")
    refute_path_exists dangling_target
  end

  def test_system_inspector_read_log_does_not_block_on_fifo
    skip "FIFOs are not available" unless File.respond_to?(:mkfifo)

    @config.ensure_directories!
    File.mkfifo(File.join(@config.logs_dir, "cron.log"))

    inspector = AuditManager::SystemInspector.new(@config)
    result = Timeout.timeout(5) { inspector.read_log("cron") }
    assert_equal false, result[:exists]
    assert_empty result[:lines]
    assert_equal "", result[:content]
  end

  def test_system_inspector_clear_log_waits_for_log_writer_lock
    @config.ensure_directories!
    path = File.join(@config.logs_dir, "cron.log")
    File.write(path, "keep-until-unlocked\n")
    inspector = AuditManager::SystemInspector.new(@config)

    locked = Queue.new
    release = Queue.new
    holder = Thread.new do
      AuditManager::LogWriter.with_lock(path) do
        locked << true
        release.pop
      end
    end
    locked.pop

    cleared = Queue.new
    cleaner = Thread.new { cleared << inspector.clear_log!("cron") }

    waited = false
    begin
      Timeout.timeout(0.15) do
        sleep 0.01 while cleared.empty?
      end
    rescue Timeout::Error
      waited = true
    end
    assert waited, "clear_log! must wait for LogWriter.with_lock before truncating"
    assert_equal "keep-until-unlocked\n", File.read(path)

    release << true
    assert_equal true, cleared.pop
    assert_equal "", File.read(path)
    holder.join
    cleaner.join
  end

  def test_history_tail_reads_backwards_across_chunk_boundaries
    history = AuditManager::HistoryStore.new(@config)
    pad = "p" * 1_000
    File.open(@config.history_file, "wb") do |f|
      200.times do |i|
        f.write(JSON.generate({ "job_id" => "job-#{i}", "status" => "ok", "timestamp" => "t#{i}", "pad" => pad }) + "\n")
      end
      f.write("not json\n")
      f.write("{\"job_id\":\"bad\xFF\",\"status\":\"ok\"}\n".b)
      f.write(JSON.generate({ "job_id" => "last", "status" => "ok", "timestamp" => "t-last" }))
    end
    assert_operator File.size(@config.history_file), :>, AuditManager::HistoryStore::TAIL_CHUNK_BYTES * 2

    assert_empty history.tail(0)
    assert_empty history.tail(-1)

    records = File.stub(:binread, ->(*) { raise "full-file binread detected" }) do
      history.tail(3)
    end
    assert_equal(%w[last job-199 job-198], records.map { |r| r["job_id"] })
  end

  def test_history_tail_handles_missing_file_and_single_record_spanning_chunks
    history = AuditManager::HistoryStore.new(@config)
    assert_empty history.tail(5)

    huge_pad = "q" * ((AuditManager::HistoryStore::TAIL_CHUNK_BYTES * 2) + 123)
    File.open(@config.history_file, "wb") do |f|
      f.write(JSON.generate({ "job_id" => "first", "status" => "ok" }) + "\n")
      f.write(JSON.generate({ "job_id" => "spanned", "status" => "ok", "pad" => huge_pad }))
    end

    records = history.tail(2)
    assert_equal(%w[spanned first], records.map { |r| r["job_id"] })
    assert_equal huge_pad.bytesize, records.first["pad"].bytesize
  end

  def test_history_status_snapshot_caches_and_invalidates_on_change
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "a", "status" => "ok", "timestamp" => "t1" })
    history.append({ "job_id" => "b", "status" => "error", "timestamp" => "t2" })

    first = history.status_snapshot
    assert_equal({ total: 2, last_run_at: "t2" }, first)

    cached = JSON.stub(:parse, ->(*) { raise "cache miss on unchanged history" }) do
      history.status_snapshot
    end
    assert_equal({ total: 2, last_run_at: "t2" }, cached)

    history.append({ "job_id" => "c", "status" => "ok", "timestamp" => "t3" })
    assert_equal({ total: 3, last_run_at: "t3" }, history.status_snapshot)

    File.write(@config.history_file, JSON.generate({ "job_id" => "only", "status" => "ok", "timestamp" => "t-only" }) + "\n")
    assert_equal({ total: 1, last_run_at: "t-only" }, history.status_snapshot)
  end

  def test_history_append_holds_single_exclusive_lock_for_write_and_trim
    history = AuditManager::HistoryStore.new(@config)
    padding = "x" * 900
    total = AuditManager::HistoryStore::KEEP_RECORDS + 1_000
    File.open(@config.history_file, "w") do |f|
      total.times { |i| f.puts(JSON.generate({ "job_id" => "job-#{i}", "status" => "ok", "pad" => padding })) }
    end
    assert_operator File.size(@config.history_file), :>, AuditManager::HistoryStore::MAX_BYTES

    lock_calls = 0
    original_with_lock = AuditManager::AtomicFile.method(:with_lock)
    counting_lock = lambda do |lock_path, &blk|
      lock_calls += 1
      original_with_lock.call(lock_path, &blk)
    end

    AuditManager::AtomicFile.stub(:with_lock, counting_lock) do
      history.append({ "job_id" => "newest", "status" => "ok", "pad" => padding })
    end

    assert_equal 1, lock_calls, "append and retention trim must share one exclusive lock acquisition"
    assert_equal AuditManager::HistoryStore::KEEP_RECORDS, history.count
  end

  def test_history_dashboard_summary_matches_summary_and_uses_cached_snapshot
    history = AuditManager::HistoryStore.new(@config)
    records = [
      { "job_id" => "job-a", "status" => "ok", "timestamp" => "t1", "duration_sec" => 1.2 },
      { "job_id" => "job-b", "status" => "error", "timestamp" => "t2", "duration_sec" => 2.3 },
      { "job_id" => "job-a", "status" => "timeout", "timestamp" => "t3", "duration_sec" => 3.4 },
      { "job_id" => "job-c", "status" => "skipped_locked", "timestamp" => "t4", "duration_sec" => "not-numeric" },
      { "job_id" => "job-d", "status" => "interrupted", "timestamp" => "t5", "duration_sec" => 4.5 }
    ]
    records.each { |record| history.append(record) }

    expected = history.summary(history.all)
    actual = history.dashboard_summary

    %w[total ok error timeout skipped_locked interrupted avg_duration_sec last_run_at].each do |key|
      assert_equal expected[key], actual[key], "mismatch for #{key}"
    end
    %w[ok error timeout skipped_locked interrupted].each do |status|
      assert_equal 1, expected[status], "summary must count #{status} runs"
      assert_equal 1, actual[status], "dashboard_summary must count #{status} runs"
    end
    status_keys = %w[ok error timeout skipped_locked interrupted]
    expected_status_sum = status_keys.sum { |status| expected[status] }
    actual_status_sum = status_keys.sum { |status| actual[status] }
    assert_equal expected["total"], expected_status_sum
    assert_equal actual["total"], actual_status_sum
    assert_equal expected["last_by_job"].keys.sort, actual["last_by_job"].keys.sort
    expected["last_by_job"].each do |jid, run|
      assert_equal run["status"], actual["last_by_job"][jid]["status"]
      assert_equal run["timestamp"], actual["last_by_job"][jid]["timestamp"]
    end

    cached = JSON.stub(:parse, ->(*) { raise "cache miss on unchanged history" }) do
      history.dashboard_summary
    end
    assert_equal actual, cached
  end

  def test_history_filtered_page_and_count_matching_match_all_across_chunk_boundaries
    history = AuditManager::HistoryStore.new(@config)
    pad = "p" * 1_500
    total = 120
    File.open(@config.history_file, "wb") do |file|
      total.times do |i|
        status = %w[ok error timeout skipped_locked][i % 4]
        job = i.even? ? "job-even" : "job-odd"
        file.write(JSON.generate({ "job_id" => job, "status" => status, "timestamp" => "t#{i}", "pad" => pad }) + "\n")
      end
      file.write("not json\n")
      file.write("{\"job_id\":\"bad\xFF\",\"status\":\"ok\"}\n".b)
    end
    assert_operator File.size(@config.history_file), :>, AuditManager::HistoryStore::TAIL_CHUNK_BYTES * 2

    all = history.all
    filters = [
      { job_id: nil, status: nil },
      { job_id: "job-even", status: nil },
      { job_id: nil, status: "ok" },
      { job_id: "job-even", status: "error" },
      { job_id: "missing", status: nil }
    ]

    filters.each do |filter|
      expected_all = all.select do |record|
        (filter[:job_id].nil? || record["job_id"] == filter[:job_id]) &&
          (filter[:status].nil? || record["status"] == filter[:status])
      end
      assert_equal expected_all.size, history.count_matching(**filter), "count mismatch for #{filter.inspect}"

      [0, 5, 25].each do |offset|
        expected = expected_all.slice(offset, 10) || []
        actual = history.filtered_page(limit: 10, offset: offset, **filter)
        assert_equal expected.map { |r| r["timestamp"] }, actual.map { |r| r["timestamp"] },
                     "page mismatch for #{filter.inspect} offset=#{offset}"
      end

      paged = []
      offset = 0
      loop do
        page = history.filtered_page(limit: 7, offset: offset, **filter)
        break if page.empty?

        paged.concat(page.map { |r| r["timestamp"] })
        offset += 7
      end
      assert_equal expected_all.map { |r| r["timestamp"] }, paged, "full page walk mismatch for #{filter.inspect}"
    end

    assert_empty history.filtered_page(limit: 0, offset: 0)
    assert_empty history.filtered_page(limit: -3, offset: 0)

    JSON.stub(:parse, ->(*) { raise "unexpected scan for blank filters" }) do
      assert_equal total, history.count_matching(job_id: nil, status: nil)
      assert_equal total, history.count_matching(job_id: "", status: "")
    end
  end

  def test_dashboard_get_uses_single_locked_dashboard_page_without_history_all
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "job-a", "status" => "ok", "timestamp" => "t1" })
    history.append({ "job_id" => "job-b", "status" => "error", "timestamp" => "t2" })

    fake_history = Object.new
    fake_history.define_singleton_method(:dashboard_page) do |limit:, offset: 0, job_id: nil, status: nil, sort: nil, sort_dir: nil, &blk|
      history.dashboard_page(limit: limit, offset: offset, job_id: job_id, status: status, sort: sort, sort_dir: sort_dir, &blk)
    end
    %i[dashboard_summary count_matching filtered_page].each do |method_name|
      fake_history.define_singleton_method(method_name) do |*|
        raise "dashboard GET must not call HistoryStore##{method_name} outside dashboard_page"
      end
    end
    fake_history.define_singleton_method(:all) do |*|
      raise "dashboard GET must not call HistoryStore#all"
    end

    AuditManager::HistoryStore.stub(:new, ->(*) { fake_history }) do
      get "/"
      assert_predicate last_response, :ok?
      assert_includes last_response.body, 'data-total-runs="2"'

      get "/?job_id=job-a&status=ok"
      assert_predicate last_response, :ok?
      assert_includes last_response.body, '<span class="count-pill num">1</span>'

      get "/?page=99"
      assert_predicate last_response, :ok?
      assert_includes last_response.body, '<span class="count-pill num">2</span>'
      assert_includes last_response.body, "job-a"
      assert_includes last_response.body, "job-b"
    end
  end

  def test_history_dashboard_page_reads_total_summary_and_page_under_one_lock
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "job-a", "status" => "ok", "timestamp" => "t1" })

    lock_calls = 0
    original_with_shared_lock = history.method(:with_shared_lock)
    counting_lock = lambda do |&blk|
      lock_calls += 1
      original_with_shared_lock.call(&blk)
    end
    yielded_summary = nil
    total, entries = history.stub(:with_shared_lock, counting_lock) do
      history.dashboard_page(limit: 25, offset: 0, job_id: "", status: "") { |s| yielded_summary = s }
    end

    assert_equal 1, lock_calls, "summary, count and page must share one locked read"
    assert_equal 1, total
    assert_equal(["job-a"], entries.map { |r| r["job_id"] })
    assert_equal 1, yielded_summary["total"]
  end

  def test_dashboard_get_renders_consistent_snapshot_when_run_appends_during_request
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "job-a", "status" => "ok", "timestamp" => "t1" })

    # A run appended right after the dashboard's single locked read must not
    # leave the count pill / data-total-runs disagreeing with the rendered rows.
    appended = false
    original_dashboard_page = history.method(:dashboard_page)
    concurrent_append = lambda do |**kwargs, &blk|
      result = original_dashboard_page.call(**kwargs, &blk)
      unless appended
        appended = true
        history.append({ "job_id" => "job-b", "status" => "ok", "timestamp" => "t2" })
      end
      result
    end

    AuditManager::HistoryStore.stub(:new, ->(*) { history }) do
      history.stub(:dashboard_page, concurrent_append) do
        get "/"
      end
    end

    assert_predicate last_response, :ok?
    assert appended, "concurrent append must have happened during the request"
    assert_includes last_response.body, 'data-total-runs="1"'
    assert_includes last_response.body, '<span class="count-pill num">1</span>'
    assert_includes last_response.body, "job-a"
    refute_includes last_response.body, "job-b"
  end

  def test_history_dashboard_page_single_pass_filter_counts_and_clamped_page
    history = AuditManager::HistoryStore.new(@config)
    [
      { "job_id" => "job-a", "status" => "ok", "timestamp" => "t1" },
      { "job_id" => "job-a", "status" => "error", "timestamp" => "t2" },
      { "job_id" => "job-b", "status" => "ok", "timestamp" => "t3" },
      { "job_id" => "job-a", "status" => "ok", "timestamp" => "t4" },
      { "job_id" => "job-a", "status" => "timeout", "timestamp" => "t5" }
    ].each { |record| history.append(record) }

    yielded_counts = nil
    yielded_summary = nil
    total, entries = history.dashboard_page(limit: 2, offset: 99, job_id: "job-a") do |summary, status_counts|
      yielded_summary = summary
      yielded_counts = status_counts
    end

    assert_equal 4, total
    assert_equal %w[t2 t1], entries.map { |r| r["timestamp"] }, "out-of-range offset clamps to the final page"
    assert_equal({ "ok" => 2, "error" => 1, "timeout" => 1 }, yielded_counts.select { |_k, v| v.positive? })
    assert_equal 5, yielded_summary["total"]
    assert_equal "t5", yielded_summary["last_run_at"]
  end

  def test_duration_sort_places_invalid_durations_last_in_both_directions
    history = AuditManager::HistoryStore.new(@config)
    [
      { "job_id" => "no-duration", "status" => "ok", "timestamp" => "t1" },
      { "job_id" => "string-duration", "status" => "ok", "timestamp" => "t2", "duration_sec" => "12.5" },
      { "job_id" => "short", "status" => "ok", "timestamp" => "t3", "duration_sec" => 1.2 },
      { "job_id" => "long", "status" => "ok", "timestamp" => "t4", "duration_sec" => 42.0 },
      { "job_id" => "negative", "status" => "ok", "timestamp" => "t5", "duration_sec" => -3.0 }
    ].each { |record| history.append(record) }

    ids = lambda do |dir|
      _, entries = history.dashboard_page(limit: 10, sort: "duration", sort_dir: dir)
      entries.map { |entry| entry["job_id"] }
    end

    assert_equal %w[long short negative string-duration no-duration], ids.call("desc")
    assert_equal %w[short long negative string-duration no-duration], ids.call("asc")
  end

  def test_dashboard_page_sorted_views_clamp_out_of_range_offset_to_final_page
    history = AuditManager::HistoryStore.new(@config)
    [
      { "job_id" => "a", "status" => "ok", "timestamp" => "t1", "duration_sec" => 3.0 },
      { "job_id" => "b", "status" => "ok", "timestamp" => "t2", "duration_sec" => 1.0 },
      { "job_id" => "c", "status" => "ok", "timestamp" => "t3", "duration_sec" => 2.0 }
    ].each { |record| history.append(record) }

    total, entries = history.dashboard_page(limit: 2, offset: 99, sort: "duration", sort_dir: "desc")
    assert_equal 3, total
    assert_equal %w[b], entries.map { |r| r["job_id"] }, "duration-sorted offset past the end clamps to the final page"

    total, entries = history.dashboard_page(limit: 2, offset: 99, sort: "time", sort_dir: "asc")
    assert_equal 3, total
    assert_equal %w[c], entries.map { |r| r["job_id"] }, "time-asc offset past the end clamps to the final page"
  end

  def test_dashboard_page_false_filters_behave_as_no_filter
    history = AuditManager::HistoryStore.new(@config)
    [
      { "job_id" => "a", "status" => "ok", "timestamp" => "t1" },
      { "job_id" => "b", "status" => "error", "timestamp" => "t2" }
    ].each { |record| history.append(record) }

    total, entries = history.dashboard_page(limit: 10, job_id: false)
    assert_equal 2, total
    assert_equal(%w[t2 t1], entries.map { |r| r["timestamp"] })

    total, entries = history.dashboard_page(limit: 10, status: false)
    assert_equal 2, total
    assert_equal(%w[t2 t1], entries.map { |r| r["timestamp"] })
  end

  def test_dashboard_page_non_positive_limit_returns_empty_without_yielding
    history = AuditManager::HistoryStore.new(@config)
    history.append({ "job_id" => "a", "status" => "ok" })

    yielded = false
    total, entries = history.dashboard_page(limit: 0) { yielded = true }
    assert_equal 0, total
    assert_empty entries
    refute yielded, "limit <= 0 short-circuits before any scan, so the block must not run"
  end

  def test_dashboard_page_missing_file_yields_empty_summary
    FileUtils.rm_f(@config.history_file)
    history = AuditManager::HistoryStore.new(@config)

    yielded_summary = nil
    yielded_counts = nil
    total, entries = history.dashboard_page(limit: 5) do |summary, status_counts|
      yielded_summary = summary
      yielded_counts = status_counts
    end
    assert_equal 0, total
    assert_empty entries
    assert_equal 0, yielded_summary["total"]
    assert_nil yielded_summary["last_run_at"]
    assert_equal 0, yielded_counts["ok"]
  end

  def test_dashboard_page_summary_tolerates_corrupt_lines_and_missing_fields
    history = AuditManager::HistoryStore.new(@config)
    File.open(@config.history_file, "w") do |f|
      f.puts JSON.generate({ "job_id" => "a", "status" => "ok", "timestamp" => "t1", "duration_sec" => 2.0 })
      f.puts "not json"
      f.puts "123"
      f.puts JSON.generate({ "foo" => 1 })
      f.puts JSON.generate({ "job_id" => "b", "status" => "error", "timestamp" => "t2", "duration_sec" => "9" })
    end

    yielded_summary = nil
    total, entries = history.dashboard_page(limit: 10) { |summary, _counts| yielded_summary = summary }
    assert_equal 3, total, "only hash records count; corrupt/non-object lines are skipped"
    assert_equal 3, yielded_summary["total"]
    assert_equal 1, yielded_summary["ok"]
    assert_equal 1, yielded_summary["error"]
    assert_in_delta 2.0, yielded_summary["avg_duration_sec"], 0.001, "only numeric durations average"
    assert_equal %w[a b], yielded_summary["last_by_job"].keys.sort
    assert_equal 3, entries.size
  end

  def test_dashboard_page_warm_cache_matches_snapshot_summary
    history = AuditManager::HistoryStore.new(@config)
    [
      { "job_id" => "a", "status" => "ok", "timestamp" => "t1", "duration_sec" => 1.0 },
      { "job_id" => "b", "status" => "error", "timestamp" => "t2", "duration_sec" => 3.0 },
      { "job_id" => "a", "status" => "ok", "timestamp" => "t3", "duration_sec" => 2.0 }
    ].each { |record| history.append(record) }

    warmed_summary = history.dashboard_summary
    snapshot = history.status_snapshot
    assert_equal 3, snapshot[:total]

    yielded_summary = nil
    yielded_counts = nil
    total, entries = history.dashboard_page(limit: 2, offset: 0) do |summary, status_counts|
      yielded_summary = summary
      yielded_counts = status_counts
    end
    assert_equal snapshot[:total], total
    assert_equal warmed_summary["total"], yielded_summary["total"]
    assert_equal warmed_summary["ok"], yielded_summary["ok"]
    assert_equal warmed_summary["error"], yielded_summary["error"]
    assert_equal warmed_summary["avg_duration_sec"], yielded_summary["avg_duration_sec"]
    assert_equal warmed_summary["last_by_job"], yielded_summary["last_by_job"]
    assert_equal warmed_summary["ok"], yielded_counts["ok"]
    assert_equal(%w[t3 t2], entries.map { |r| r["timestamp"] })

    # A later append invalidates the cache; the next page must reflect it.
    history.append({ "job_id" => "a", "status" => "timeout", "timestamp" => "t4" })
    total, entries = history.dashboard_page(limit: 1, offset: 0)
    assert_equal 4, total
    assert_equal(%w[t4], entries.map { |r| r["timestamp"] })
  end

  def test_log_sanitizer_strip_escape_sequences_removes_invisible_format_chars
    raw = "\e[31mred\e[0m\n\tok\u202Espoof\u2066\uFEFF\u200B\u200D\u200C"
    cleaned = AuditManager::LogSanitizer.strip_escape_sequences(raw)

    assert_equal "red\n\tokspoof\u200D\u200C", cleaned
  end

  def test_snapshot_accumulator_matches_forward_and_reverse_scans
    records = [
      { "job_id" => "a", "status" => "ok", "timestamp" => "t1", "duration_sec" => 1.5 },
      { "job_id" => "b", "status" => "error", "timestamp" => "t2", "duration_sec" => 2.5 },
      { "job_id" => "a", "status" => "timeout", "timestamp" => "t3", "duration_sec" => "bad" },
      { "job_id" => "c", "status" => "custom", "timestamp" => "t4" }
    ]

    forward = AuditManager::HistoryStore::SnapshotAccumulator.new(newest_first: false)
    records.each { |record| forward.add(record) }
    reverse = AuditManager::HistoryStore::SnapshotAccumulator.new(newest_first: true)
    records.reverse_each { |record| reverse.add(record) }
    assert_equal forward.to_snapshot, reverse.to_snapshot
    assert_equal "t4", forward.to_snapshot[:last_run_at]
    assert_equal({ "status" => "timeout", "timestamp" => "t3" }, forward.to_snapshot[:last_by_job]["a"])
    assert_equal 2, forward.to_snapshot[:duration_count]
    assert_in_delta 4.0, forward.to_snapshot[:duration_sum], 0.001

    history = AuditManager::HistoryStore.new(@config)
    records.each { |record| history.append(record) }
    expected = history.dashboard_summary
    yielded = nil
    history.dashboard_page(limit: 2, job_id: "a") { |summary, _counts| yielded = summary }
    assert_equal expected, yielded, "dashboard_page and dashboard_summary must derive identical snapshots"
  end

  def test_system_inspector_chain_running_and_active_runs_probe_locks
    @config.ensure_directories!
    inspector = AuditManager::SystemInspector.new(@config)
    job_lock = File.join(@config.job_locks_dir, "active-job.lock")
    chain_lock = File.join(@config.chain_locks_dir, "active-chain.lock")
    stale_lock = File.join(@config.job_locks_dir, "stale-job.lock")
    File.write(job_lock, "")
    File.write(chain_lock, "")
    File.write(stale_lock, "")
    File.write(File.join(@config.locks_dir, "chains.lock"), "")
    File.write(File.join(@config.locks_dir, "_worktree_gc.lock"), "")
    File.write(File.join(@config.locks_dir, "log-abc123.lock"), "")

    assert_equal false, inspector.chain_running?("../escape")
    assert_equal false, inspector.chain_running?("active-chain")
    assert_equal false, inspector.any_chain_running?

    File.open(job_lock, File::RDWR) do |job_holder|
      job_holder.flock(File::LOCK_EX | File::LOCK_NB)
      File.open(chain_lock, File::RDWR) do |chain_holder|
        chain_holder.flock(File::LOCK_EX | File::LOCK_NB)
        assert_equal true, inspector.chain_running?("active-chain")
        assert_equal true, inspector.any_chain_running?

        active = inspector.active_runs
        assert_equal [
          { "kind" => "chain", "id" => "active-chain", "lock_file" => chain_lock },
          { "kind" => "job", "id" => "active-job", "lock_file" => job_lock }
        ], active
        assert_equal(false, active.any? { |entry| entry["lock_file"].include?("chains.lock") })
        assert_equal(false, active.any? { |entry| entry["lock_file"].include?("_worktree_gc.lock") })

        entries = inspector.lock_entries
        assert_equal([chain_lock, job_lock, stale_lock], entries.map { |e| e["lock_file"] })
        assert_equal([true, true, false], entries.map { |e| e["active"] })
      end
    end
    assert_empty inspector.active_runs
    assert_equal false, inspector.any_chain_running?
  end

  def test_system_inspector_unknown_locks_are_never_reported_as_idle
    @config.ensure_directories!
    inspector = AuditManager::SystemInspector.new(@config)
    symlink_path = File.join(@config.chain_locks_dir, "symlink-chain.lock")
    File.symlink(File.join(@tmp_dir, "missing-target.lock"), symlink_path)

    begin
      assert_equal :unknown, inspector.chain_running?("symlink-chain")
      assert_equal true, inspector.any_chain_running?
      active = inspector.active_runs
      assert_equal 1, active.size
      assert_equal({ "kind" => "chain", "id" => "symlink-chain", "lock_file" => symlink_path, "status" => "unknown" }, active.first)
      entries = inspector.lock_entries
      assert_equal 1, entries.size
      assert_nil entries.first["active"]
      assert_equal "unknown", entries.first["status"]
      assert_equal true, AuditManager::WorktreeGC.new(@config).send(:chain_running?)
    ensure
      FileUtils.rm_f(symlink_path)
    end
  end
end

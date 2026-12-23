# frozen_string_literal: true

require "fileutils"
require "json"

module AuditManager
  class HistoryStore
    MAX_BYTES = 5 * 1024 * 1024
    KEEP_RECORDS = 5_000

    def initialize(config)
      @config = config
      @config.ensure_directories!
    end

    def append(record)
      line = JSON.generate(record) + "\n"
      with_exclusive_lock do
        File.open(@config.history_file, File::WRONLY | File::APPEND | File::CREAT, 0o600) do |f|
          f.write(line)
          f.flush
        end
      end
      begin
        trim_if_oversized
      rescue SystemCallError => e
        # The record is already durable. Signal retention separately so a
        # caller can keep the run result instead of mistaking this for a
        # failed persistence and writing a duplicate error record.
        raise RetentionError, "History retention failed after the record was persisted: #{e.message}"
      end
      record
    end

    def all(limit: nil)
      return [] unless File.exist?(@config.history_file)

      return [] if limit && limit <= 0
      return tail(limit) if limit

      entries = []
      with_shared_lock do
        File.open(@config.history_file, File::RDONLY) do |file|
          file.each_line do |line|
            parsed = parse_record_line(line)
            entries << parsed if parsed
          end
        end
      end

      entries.reverse!
      entries
    end

    # Newest-first records without parsing the whole file: scans lines from
    # the end and stops once `limit` valid records are collected.
    def tail(limit)
      entries = []
      with_shared_lock do
        File.open(@config.history_file, File::RDONLY) do |file|
          file.readlines.reverse_each do |line|
            parsed = parse_record_line(line)
            next unless parsed

            entries << parsed
            break if entries.size >= limit
          end
        end
      end
      entries
    end

    # Count only valid parsed records, matching `all` and `summary` so
    # `/api/status` total_runs never disagrees with the visible history.
    def count
      all.size
    rescue SystemCallError
      0
    end

    def summary(records = nil)
      runs = (records || all).grep(Hash)
      total = runs.size
      counts = { "ok" => 0, "error" => 0, "timeout" => 0, "skipped_locked" => 0 }
      durations = []
      last_by_job = {}

      runs.each do |run|
        next unless run.is_a?(Hash)

        status = run["status"].to_s
        counts[status] = (counts[status] || 0) + 1
        durations << run["duration_sec"].to_f if run["duration_sec"].is_a?(Numeric)

        jid = run["job_id"]
        last_by_job[jid] ||= run if jid
      end

      avg_duration = durations.empty? ? 0.0 : (durations.sum / durations.size).round(2)

      {
        "total" => total,
        "ok" => counts["ok"],
        "error" => counts["error"],
        "timeout" => counts["timeout"],
        "skipped_locked" => counts["skipped_locked"],
        "avg_duration_sec" => avg_duration,
        "last_run_at" => runs.first&.dig("timestamp"),
        "last_by_job" => last_by_job
      }
    end

    private

    # All append/trim/read operations coordinate on a stable lock file rather
    # than the history inode: retention replaces the file via rename, so the
    # inode changes and locking it would let a reader wait on the wrong file.
    # Readers take LOCK_SH across the whole read+parse window (#71); writers
    # take LOCK_EX. A reader therefore never observes a partial rewrite.
    def lock_path
      File.join(@config.locks_dir, "_history_store.lock")
    end

    def with_exclusive_lock(&)
      AtomicFile.with_lock(lock_path, &)
    end

    def with_shared_lock
      FileUtils.mkdir_p(File.dirname(lock_path))
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |file|
        file.flock(File::LOCK_SH)
        yield
      ensure
        file.flock(File::LOCK_UN)
      end
    end

    def parse_record_line(line)
      text = line.dup.force_encoding(Encoding::UTF_8)
      return nil unless text.valid_encoding?

      stripped = text.strip
      return nil if stripped.empty?

      parsed = JSON.parse(stripped)
      parsed if parsed.is_a?(Hash)
    rescue JSON::ParserError, EncodingError, ArgumentError
      nil
    end

    # Retention: once the file grows past MAX_BYTES, build the retained lines
    # in a temp file and atomically rename it over the history file. The live
    # file is never truncated first, so a failed write leaves the original
    # history fully readable and the error surfaces to the caller.
    def trim_if_oversized
      with_exclusive_lock do
        path = @config.history_file
        next unless File.exist?(path) && File.size(path) > MAX_BYTES

        lines = File.binread(path).lines
        kept = retained_lines(lines)
        next if kept == lines

        tmp = "#{path}.tmp.#{Process.pid}.#{Thread.current.object_id}"
        begin
          File.open(tmp, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600) do |f|
            kept.each { |line| f.write(line.b) }
            f.flush
          end
          File.rename(tmp, path)
        ensure
          FileUtils.rm_f(tmp)
        end
      end
    end

    # Keep the newest KEEP_RECORDS lines, walking newest-to-oldest so a single
    # oversized line cannot wipe out the whole history. An oversized newest line
    # is capped into a valid JSON record; other oversized lines are skipped.
    def retained_lines(lines)
      kept = []
      bytes = 0
      lines.last(KEEP_RECORDS).reverse_each.with_index do |line, index|
        candidate = index.zero? ? cap_oversized_line(line) : line
        next unless candidate && candidate.bytesize <= MAX_BYTES
        next if bytes + candidate.bytesize > MAX_BYTES

        kept << candidate
        bytes += candidate.bytesize
      end
      kept.reverse
    end

    def cap_oversized_line(line)
      return line if line.bytesize <= MAX_BYTES

      text = line.dup.force_encoding(Encoding::UTF_8)
      return nil unless text.valid_encoding?

      record = JSON.parse(text.strip)
      return nil unless record.is_a?(Hash)

      loop do
        excess = JSON.generate(record).bytesize + 1 - MAX_BYTES
        break if excess <= 0

        key, value = record.select { |_, v| v.is_a?(String) && !v.empty? }.max_by { |_, v| v.bytesize }
        return nil unless key

        # Shrink the longest string field with margin for JSON escaping.
        keep = [value.bytesize - excess - 16, 0].max
        new_value = value.byteslice(0, keep).scrub("")
        return nil if new_value == value

        record[key] = new_value
      end
      JSON.generate(record) + "\n"
    rescue JSON::ParserError, EncodingError, ArgumentError
      nil
    end
  end
end

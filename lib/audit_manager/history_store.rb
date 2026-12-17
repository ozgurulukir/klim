# frozen_string_literal: true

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
      File.open(@config.history_file, File::WRONLY | File::APPEND | File::CREAT, 0o600) do |f|
        f.flock(File::LOCK_EX)
        f.write(line)
        f.flush
      ensure
        f.flock(File::LOCK_UN)
      end
      trim_if_oversized
      record
    end

    def all(limit: nil)
      return [] unless File.exist?(@config.history_file)

      return [] if limit && limit <= 0
      return tail(limit) if limit

      entries = []
      with_shared_lock do |file|
        file.each_line do |line|
          parsed = parse_record_line(line)
          entries << parsed if parsed
        end
      end

      entries.reverse!
      entries
    end

    # Newest-first records without parsing the whole file: scans lines from
    # the end and stops once `limit` valid records are collected.
    def tail(limit)
      entries = []
      with_shared_lock do |file|
        file.readlines.reverse_each do |line|
          parsed = parse_record_line(line)
          next unless parsed

          entries << parsed
          break if entries.size >= limit
        end
      end
      entries
    end

    def count
      return 0 unless File.exist?(@config.history_file)

      File.foreach(@config.history_file).count { |line| !line.strip.empty? }
    rescue SystemCallError
      0
    end

    def summary(records = nil)
      runs = (records || all).select { |run| run.is_a?(Hash) }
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

    # Hold LOCK_SH across the entire read+parse window, matching the LOCK_EX
    # used by append and trim. A reader can no longer observe a line being
    # rewound/truncated mid-write; any parse failure left is genuine stored
    # corruption, which callers tolerate as before.
    def with_shared_lock
      File.open(@config.history_file, File::RDONLY) do |file|
        file.flock(File::LOCK_SH)
        yield file
      ensure
        file.flock(File::LOCK_UN)
      end
    end

    def parse_record_line(line)
      stripped = line.strip
      return nil if stripped.empty?

      parsed = JSON.parse(stripped)
      parsed if parsed.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    # Retention: once the file grows past MAX_BYTES, rewrite it in place
    # (same inode, under the append lock file) keeping only the newest
    # KEEP_RECORDS lines so polling/reads stay bounded.
    def trim_if_oversized
      return unless File.exist?(@config.history_file) && File.size(@config.history_file) > MAX_BYTES

      AtomicFile.with_lock(File.join(@config.locks_dir, "_history_store.lock")) do
        # Hold the history file's own lock across read -> truncate -> write so a
        # concurrent append cannot land between the read and the truncation.
        File.open(@config.history_file, File::RDWR) do |f|
          f.flock(File::LOCK_EX)
          lines = f.readlines
          next if lines.size <= KEEP_RECORDS

          f.rewind
          f.truncate(0)
          f.write(lines.last(KEEP_RECORDS).join)
          f.flush
        ensure
          f.flock(File::LOCK_UN)
        end
      end
    rescue SystemCallError
      nil
    end
  end
end

# frozen_string_literal: true

require "json"

module AuditManager
  class HistoryStore
    def initialize(config)
      @config = config
      @config.ensure_directories!
    end

    def append(record)
      line = JSON.generate(record) + "\n"
      File.open(@config.history_file, File::WRONLY | File::APPEND | File::CREAT, 0o644) do |f|
        f.flock(File::LOCK_EX)
        f.write(line)
        f.flush
      ensure
        f.flock(File::LOCK_UN)
      end
      record
    end

    def all(limit: nil)
      return [] unless File.exist?(@config.history_file)

      entries = []
      File.foreach(@config.history_file) do |line|
        stripped = line.strip
        next if stripped.empty?

        entries << JSON.parse(stripped)
      rescue JSON::ParserError
        next
      end

      entries.reverse!
      limit ? entries.first(limit) : entries
    end

    def summary(records = nil)
      runs = records || all
      total = runs.size
      counts = { "ok" => 0, "error" => 0, "timeout" => 0, "skipped_locked" => 0 }
      durations = []
      last_by_job = {}

      runs.each do |run|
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
  end
end

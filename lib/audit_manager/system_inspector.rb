# frozen_string_literal: true

module AuditManager
  # Read-only runtime inspection for job locks, latest reports, and whitelisted logs.
  class SystemInspector
    ALLOWED_LOGS = {
      "ui-spawn" => "ui-spawn.log",
      "cron" => "cron.log"
    }.freeze

    def initialize(config)
      @config = config
    end

    def job_running?(job_id)
      lock_path = File.join(@config.locks_dir, "#{job_id}.lock")
      return false unless File.exist?(lock_path)

      File.open(lock_path, File::RDWR) do |f|
        if f.flock(File::LOCK_EX | File::LOCK_NB)
          f.flock(File::LOCK_UN)
          false
        else
          true
        end
      end
    rescue SystemCallError
      false
    end

    def latest_report_path(job)
      report_dir = File.expand_path(job["report_dir"] || @config.reports_dir)
      latest = File.join(report_dir, "latest-#{job["id"]}.md")
      return nil unless File.exist?(latest)

      File.realpath(latest)
    rescue SystemCallError
      nil
    end

    def err_log_for_report(report_file)
      return nil if report_file.to_s.empty?

      candidate = report_file.sub(/\.md\z/, ".err.log")
      File.file?(candidate) ? candidate : nil
    end

    def read_log(key, tail_lines: 200)
      filename = ALLOWED_LOGS[key.to_s]
      return nil unless filename

      path = File.join(@config.logs_dir, filename)
      return { key: key, filename: filename, exists: false, content: "" } unless File.file?(path)

      lines = File.readlines(path, chomp: true)
      {
        key: key,
        filename: filename,
        exists: true,
        total_lines: lines.size,
        content: lines.last(tail_lines).join("\n")
      }
    end

    def clear_log!(key)
      filename = ALLOWED_LOGS[key.to_s]
      return false unless filename

      @config.ensure_directories!
      path = File.join(@config.logs_dir, filename)
      File.write(path, "")
      true
    end
  end
end
